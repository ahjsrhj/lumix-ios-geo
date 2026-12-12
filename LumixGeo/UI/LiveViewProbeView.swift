#if DEBUG || LIVEVIEW_PROBE
import Foundation
import Network
import Security
import SwiftUI
import UIKit

#if canImport(Darwin)
import Darwin
#endif

/// Phase 0 真机协议探针。
///
/// 这个页面刻意不依赖 `CameraLiveViewService`：Wave 1 时生产监看服务尚未落地，
/// 探针只借用 HTTPS 快照与底层 UDP/DTLS 能力，把相机真实行为记录下来回写 `findings.md`。
/// 所有网络与证书细节都集中在本文件内，避免探针代码反向污染生产状态机。
struct LiveViewProbeView: View {
    @EnvironmentObject private var coordinator: GeoSyncCoordinator
    @Environment(\.dismiss) private var dismiss
    @StateObject private var runner = LiveViewProbeRunner()

    @State private var sendRecMode = true
    @State private var sendPlayModeOnExit = true
    /// 默认跳过 Pin：探针的首要目标是采集相机真实叶证书指纹，而不是复现生产拒绝路径。
    @State private var skipCertificatePin = true

    private var isWiFiReady: Bool {
        coordinator.wifiManager.state == .ready
    }

    var body: some View {
        NavigationStack {
            ZStack {
                GlassAmbientCanvas()

                ScrollView {
                    LazyVStack(spacing: 16) {
                        configurationCard
                        statusCard
                        logCard
                    }
                    .padding(.horizontal)
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                }
            }
            .navigationTitle("Live View 协议探针")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        runner.stop()
                        dismiss()
                    }
                }

                ToolbarItem(placement: .primaryAction) {
                    ShareLink(item: runner.exportText) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .disabled(runner.logText.isEmpty)
                    .accessibilityLabel("分享探针日志")
                }
            }
            .onDisappear {
                runner.stop()
            }
        }
    }

    // MARK: - 配置

    private var configurationCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            GlassCardHeader("探针配置", systemImage: "slider.horizontal.3")

            Toggle(isOn: $sendRecMode) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("发送 camcmd recmode")
                    Text("验证进入录制模式是否是起流前置条件。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(runner.isRunning)

            Toggle(isOn: $sendPlayModeOnExit) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("退出时发送 camcmd playmode")
                    Text("验证停流后恢复相册可用性所需的时间与副作用。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(runner.isRunning)

            Toggle(isOn: $skipCertificatePin) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("跳过 DTLS 证书 Pin 比对")
                    Text("仅用于采集真实证书指纹与套件编号；关闭后按 HTTPS 指纹严格校验。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(runner.isRunning)

            if !isWiFiReady {
                Label(
                    "相机 Wi-Fi 未就绪（\(coordinator.wifiManager.state.displayName)）。请先回到控制页连接相机热点并完成鉴权。",
                    systemImage: "wifi.exclamationmark"
                )
                .font(.footnote)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    runButton
                    stopButton
                }
                VStack(spacing: 10) {
                    runButton
                    stopButton
                }
            }
            .controlSize(.large)

            Button {
                UIPasteboard.general.string = runner.exportText
            } label: {
                Label("复制探针日志", systemImage: "doc.on.doc")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .controlSize(.large)
            .disabled(runner.logText.isEmpty)
        }
        .padding()
        .liquidGlassCard()
    }

    private var runButton: some View {
        Button {
            runner.start(
                coordinator: coordinator,
                options: LiveViewProbeOptions(
                    sendRecMode: sendRecMode,
                    sendPlayModeOnExit: sendPlayModeOnExit,
                    skipCertificatePin: skipCertificatePin
                )
            )
        } label: {
            Label(runner.isRunning ? "探针运行中…" : "运行探针", systemImage: "play.fill")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glassProminent)
        .disabled(runner.isRunning || !isWiFiReady)
    }

    private var stopButton: some View {
        Button(role: .destructive) {
            runner.stop()
        } label: {
            Label("停止", systemImage: "stop.fill")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glass)
        .disabled(!runner.isRunning)
    }

    // MARK: - 状态

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            GlassCardHeader("运行状态", systemImage: "waveform.path.ecg")

            GlassStatusRow(
                title: "阶段",
                value: runner.status,
                systemImage: "point.3.connected.trianglepath.dotted"
            )
            GlassStatusRow(
                title: "相机地址",
                value: coordinator.wifiManager.httpClient.baseURL.host ?? "未知",
                systemImage: "network"
            )
            GlassStatusRow(
                title: "Authorization",
                value: coordinator.wifiManager.httpClient.authorizationHeaderFormat,
                systemImage: "key.horizontal"
            )
            GlassStatusRow(
                title: "已收数据包",
                value: "\(runner.packetCount)",
                systemImage: "square.stack.3d.up"
            )
            GlassStatusRow(
                title: "完整帧",
                value: "\(runner.frameCount)",
                systemImage: "photo"
            )
        }
        .padding()
        .liquidGlassCard()
    }

    // MARK: - 日志

    private var logCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            GlassCardHeader("探针日志", systemImage: "doc.text.magnifyingglass")

            if runner.logText.isEmpty {
                ContentUnavailableView(
                    "尚未运行探针",
                    systemImage: "waveform.slash",
                    description: Text("运行后会依次记录 HTTP 耗时、DTLS 握手、证书指纹、套件与 UDP 包统计。")
                )
                .padding(.vertical, 8)
            } else {
                ScrollView {
                    Text(runner.logText)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(maxHeight: 420)
                .background(.quaternary.opacity(0.45), in: LiquidGlass.innerShape)
            }
        }
        .padding()
        .liquidGlassCard()
    }
}

// MARK: - 运行器

private struct LiveViewProbeOptions: Sendable {
    let sendRecMode: Bool
    let sendPlayModeOnExit: Bool
    let skipCertificatePin: Bool
}

private enum LiveViewProbeError: LocalizedError {
    case notReady
    case missingSnapshot
    case invalidPort
    case timeout(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .notReady:
            return "相机 Wi-Fi 未就绪。"
        case .missingSnapshot:
            return "无法生成 Live View 会话快照（可能尚未鉴权或缺少证书指纹）。"
        case .invalidPort:
            return "相机返回的 LvPort 无效。"
        case .timeout(let detail):
            return detail
        case .cancelled:
            return "探针已停止。"
        }
    }
}

private struct LiveViewProbeHandshakeSummary: Sendable {
    var leafFingerprintHex: String?
    var pinnedMatches: Bool?
    var subject: String?
    var tlsVersion: String?
    var cipherSuite: String?
    var waitingMessages: [String] = []
}

/// 把 `sec_protocol_options_set_verify_block` 的并发回调安全地桥接回 MainActor 上的运行器。
private final class LiveViewProbeHandshakeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<LiveViewProbeHandshakeSummary, Error>?
    private var summary = LiveViewProbeHandshakeSummary()
    private var didResume = false

    func install(_ continuation: CheckedContinuation<LiveViewProbeHandshakeSummary, Error>) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
    }

    func recordCertificate(
        fingerprintHex: String?,
        pinnedMatches: Bool?,
        subject: String?
    ) {
        lock.lock()
        summary.leafFingerprintHex = fingerprintHex
        summary.pinnedMatches = pinnedMatches
        summary.subject = subject
        lock.unlock()
    }

    func recordNegotiation(tlsVersion: String, cipherSuite: String) {
        lock.lock()
        summary.tlsVersion = tlsVersion
        summary.cipherSuite = cipherSuite
        lock.unlock()
    }

    func noteWaiting(_ message: String) {
        lock.lock()
        summary.waitingMessages.append(message)
        lock.unlock()
    }

    func currentSummary() -> LiveViewProbeHandshakeSummary {
        lock.lock()
        defer { lock.unlock() }
        return summary
    }

    func resumeSuccess() {
        lock.lock()
        guard !didResume, let continuation else {
            lock.unlock()
            return
        }
        didResume = true
        self.continuation = nil
        let value = summary
        lock.unlock()
        continuation.resume(returning: value)
    }

    func resumeFailure(_ error: Error) {
        lock.lock()
        guard !didResume, let continuation else {
            lock.unlock()
            return
        }
        didResume = true
        self.continuation = nil
        lock.unlock()
        continuation.resume(throwing: error)
    }
}

private struct LiveViewProbePacketStats {
    var packetCount = 0
    var totalBytes = 0
    var minimumLength = Int.max
    var maximumLength = 0
    var lengthHistogram: [Int: Int] = [:]
    var fragmentStarts = 0
    var fragmentEnds = 0
    var fragmentCountDistribution: [Int: Int] = [:]
    var passthroughPackets = 0
    var rotateCounts: [UInt8: Int] = [:]
    var exHeaderSizes: [UInt16: Int] = [:]
    private var currentFragmentCount = 0

    mutating func observe(_ data: Data) {
        packetCount += 1
        totalBytes += data.count
        minimumLength = min(minimumLength, data.count)
        maximumLength = max(maximumLength, data.count)
        lengthHistogram[data.count, default: 0] += 1

        if let header = LumixLiveViewPacketHeader(data: data) {
            if header.sequenceNumber == 0, header.dataFlag & 0x01 != 0 {
                fragmentStarts += 1
                currentFragmentCount = 1
            } else if currentFragmentCount > 0,
                      header.sequenceNumber != LumixLiveViewPacketHeader.passThroughSequenceNumber {
                currentFragmentCount += 1
            }
            if header.dataFlag & 0x02 != 0 {
                fragmentEnds += 1
                if currentFragmentCount > 0 {
                    fragmentCountDistribution[currentFragmentCount, default: 0] += 1
                    currentFragmentCount = 0
                }
            }
            if header.isPassThrough {
                passthroughPackets += 1
            }
            exHeaderSizes[header.exHeaderSize, default: 0] += 1
            if let rotate = header.rawRotate {
                rotateCounts[rotate, default: 0] += 1
            }
        }
    }
}

@MainActor
private final class LiveViewProbeRunner: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var logText = ""
    @Published private(set) var status = "空闲"
    @Published private(set) var packetCount = 0
    @Published private(set) var frameCount = 0

    private let networkQueue = DispatchQueue(label: "lumixgeo.liveview.probe")
    private var runTask: Task<Void, Never>?
    private var runID: UUID?
    private var connection: NWConnection?

    /// 分享/复制用的日志文本：头部补隐私提示。
    /// 日志会包含相机内网地址与证书指纹（已确认不含鉴权 Token），分享前让用户自行确认。
    var exportText: String {
        let notice = "注意：日志含相机内网地址与证书指纹（不含鉴权 Token），分享前请确认\n"
        return logText.isEmpty ? notice : notice + logText
    }

    func start(coordinator: GeoSyncCoordinator, options: LiveViewProbeOptions) {
        guard !isRunning else { return }
        guard coordinator.wifiManager.state == .ready else {
            logText = "相机 Wi-Fi 未就绪，无法运行探针。\n"
            status = "Wi-Fi 未就绪"
            return
        }

        isRunning = true
        status = "准备中"
        packetCount = 0
        frameCount = 0
        logText = ""

        let id = UUID()
        runID = id
        let httpClient = coordinator.wifiManager.httpClient
        let hostHint = coordinator.wifiManager.gatewayHost

        runTask = Task { [weak self] in
            guard let self else { return }
            await self.execute(
                runID: id,
                httpClient: httpClient,
                hostHint: hostHint,
                options: options
            )
        }
    }

    func stop() {
        guard isRunning else { return }
        append("收到停止请求，正在收尾…")
        status = "停止中"
        connection?.cancel()
        runTask?.cancel()
    }

    // MARK: - 主流程

    private func execute(
        runID: UUID,
        httpClient: CameraHTTPSClient,
        hostHint: String?,
        options: LiveViewProbeOptions
    ) async {
        let streamID = UUID()
        var snapshot: LiveViewSessionSnapshot?
        var observedLvPort: UInt16?
        var observedHandshake: LiveViewProbeHandshakeSummary?
        var observedStats: LiveViewProbePacketStats?

        append("=== LumixGeo Live View Phase 0 探针 ===")
        append("时间: \(Self.timestampFormatter.string(from: Date()))")
        append("开关: recmode=\(options.sendRecMode) playmode=\(options.sendPlayModeOnExit) skipPin=\(options.skipCertificatePin)")

        do {
            guard let initialSnapshot = httpClient.makeLiveViewSnapshot(
                sessionGeneration: httpClient.sessionGeneration,
                streamID: streamID
            ) else {
                throw LiveViewProbeError.missingSnapshot
            }
            snapshot = initialSnapshot
            append("baseURL: \(initialSnapshot.baseURL.absoluteString)")
            append("host: \(initialSnapshot.baseURL.host ?? "未知")")
            append("Authorization: \(httpClient.authorizationHeaderFormat)")
            append("HTTPS pinnedFingerprint: \(Self.hexString(initialSnapshot.pinnedFingerprint))")

            var allocator = LiveViewPortAllocator()
            let udpPort = allocator.nextPort()
            append("本地 UDP 端口: \(udpPort)")

            status = "清理残留流"
            do {
                let stopResponse = try await timed("remote/stop-stream") {
                    try await httpClient.stopLiveView(snapshot: initialSnapshot, timeout: 2)
                }
                append(
                    "  ResponseCode=\(stopResponse.header?.responseCode ?? 200)，"
                    + "Result=\(stopResponse.resultCode)，严格判定=\(stopResponse.isSuccess)"
                )
            } catch {
                if Task.isCancelled || Self.isCancellation(error) {
                    throw error
                }
                // 探针继续跑：stop-stream 失败本身就是 Phase 0 要记录的行为。
                append("  [继续] 初始 stop-stream 未通过严格校验: \(Self.describe(error))")
            }

            if options.sendRecMode {
                status = "发送 recmode"
                do {
                    let commandResponse = try await timed("remote/camcmd recmode") {
                        try await httpClient.sendLiveViewCommand(
                            .recmode,
                            snapshot: initialSnapshot,
                            timeout: 5,
                            mutatesLiveAuthState: true
                        )
                    }
                    append("  ResponseCode=\(commandResponse.header?.responseCode ?? 200)，isSuccess=\(commandResponse.isSuccess)")
                } catch {
                    if Task.isCancelled || Self.isCancellation(error) {
                        throw error
                    }
                    append("  [继续] recmode 失败: \(Self.describe(error))")
                }

                // recmode 可能触发鉴权头格式学习，重新取一次快照把最新格式带到后续请求。
                if let refreshed = httpClient.makeLiveViewSnapshot(
                    sessionGeneration: httpClient.sessionGeneration,
                    streamID: streamID
                ) {
                    snapshot = refreshed
                    append("  Authorization 更新为: \(refreshed.authHeaderStyle.rawValue)（\(httpClient.authorizationHeaderFormat)）")
                }
            } else {
                append("[HTTP] 已跳过 camcmd recmode")
            }

            guard let activeSnapshot = snapshot else {
                throw LiveViewProbeError.missingSnapshot
            }

            status = "请求 start-stream"
            let startResponse = try await timed("remote/start-stream") {
                try await httpClient.startLiveView(
                    udpPort: udpPort,
                    snapshot: activeSnapshot,
                    timeout: 10
                )
            }
            append("  ResponseCode=\(startResponse.header?.responseCode ?? 200)，Result=\(startResponse.resultCode)")
            if !startResponse.isSuccess {
                append("  [警告] start-stream 严格判定失败（要求 ResponseCode=200 且 Result=0）")
            }

            status = "请求 get-lvport"
            let lvPort = try await timed("remote/get-lvport") {
                try await httpClient.fetchLiveViewPort(snapshot: activeSnapshot, timeout: 5)
            }
            guard lvPort > 0 else {
                throw LiveViewProbeError.invalidPort
            }
            observedLvPort = lvPort
            append("  ResponseCode=200（严格校验通过），LvPort=\(lvPort)")

            let remoteHost = activeSnapshot.baseURL.host ?? hostHint ?? "192.168.54.1"
            status = "DTLS 握手"
            append("[DTLS] 目标 \(remoteHost):\(lvPort)，本地 UDP \(udpPort)")

            do {
                let summary = try await startNWDTLS(
                    localPort: udpPort,
                    remoteHost: remoteHost,
                    remotePort: lvPort,
                    snapshot: activeSnapshot,
                    skipCertificatePin: options.skipCertificatePin,
                    timeout: 12
                )
                observedHandshake = summary
                append("[DTLS] NWConnection 握手成功")
                appendHandshakeSummary(summary)

                status = "接收 UDP 包"
                let stats = try await receivePackets(
                    streamID: streamID,
                    maxPackets: 80,
                    maxSeconds: 8
                )
                observedStats = stats
                appendPacketStats(stats)
            } catch {
                append("[DTLS] NWConnection 握手/收包失败: \(Self.describe(error))")
                connection?.cancel()
                connection = nil

                if Task.isCancelled || Self.isCancellation(error) {
                    append("[DTLS] 探针已停止，跳过 BSD 回退")
                } else {
                    // 等内核真正释放 NWConnection 绑定的本地端口，否则 BSD bind 会 EADDRINUSE。
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    append("[DTLS] 回退未 connect 的 BSD UDP socket（sendto ClientHello + recvfrom）…")
                    status = "BSD UDP 回退"
                    let fallback = await Task.detached(priority: .userInitiated) {
                        Self.runBSDUDPFallback(
                            localPort: udpPort,
                            remoteHost: remoteHost,
                            remotePort: lvPort
                        )
                    }.value
                    append(fallback)
                }
            }
        } catch {
            append("[探针] 中止: \(Self.describe(error))")
        }

        status = "收尾"
        await cleanup(
            httpClient: httpClient,
            snapshot: snapshot,
            sendPlayMode: options.sendPlayModeOnExit
        )

        append("--- 汇总 ---")
        append("host=\(snapshot?.baseURL.host ?? hostHint ?? "未知")")
        append("LvPort=\(observedLvPort.map { String($0) } ?? "未取得")")
        if let observedHandshake {
            append(
                "DTLS=\(observedHandshake.tlsVersion ?? "未知"), "
                + "cipher=\(observedHandshake.cipherSuite ?? "未知"), "
                + "leafSHA256=\(observedHandshake.leafFingerprintHex ?? "未知"), "
                + "pinMatch=\(observedHandshake.pinnedMatches.map { $0 ? "是" : "否" } ?? "未知")"
            )
        }
        if let observedStats {
            append("packets=\(observedStats.packetCount), frames=\(frameCount)")
        }
        append("=== 探针结束 ===")
        status = "完成"
        isRunning = false
        runTask = nil
        if self.runID == runID {
            self.runID = nil
        }
    }

    private func cleanup(
        httpClient: CameraHTTPSClient,
        snapshot: LiveViewSessionSnapshot?,
        sendPlayMode: Bool
    ) async {
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil

        guard let snapshot else { return }

        // 用 detached task 执行收尾，避免主 Task 已被取消时 URLSession 立刻抛取消错误，
        // 导致 stop-stream / playmode 根本没有发到相机。
        let result = await Task.detached(priority: .userInitiated) { () -> [String] in
            var lines: [String] = []
            // 即使 start-stream 在客户端侧抛错，相机也可能已经起流；退出时无条件 best-effort 停流。
            let start = Date()
            do {
                let response = try await httpClient.stopLiveView(snapshot: snapshot, timeout: 2)
                let elapsed = Int(Date().timeIntervalSince(start) * 1000)
                lines.append("[HTTP] 退出 remote/stop-stream: \(elapsed) ms, ResponseCode=\(response.header?.responseCode ?? 200)")
            } catch {
                let elapsed = Int(Date().timeIntervalSince(start) * 1000)
                lines.append("[HTTP] 退出 remote/stop-stream 失败（\(elapsed) ms）: \(Self.describe(error))")
            }
            if sendPlayMode {
                let start = Date()
                do {
                    let response = try await httpClient.sendLiveViewCommand(
                        .playmode,
                        snapshot: snapshot,
                        timeout: 3,
                        mutatesLiveAuthState: false
                    )
                    let elapsed = Int(Date().timeIntervalSince(start) * 1000)
                    lines.append("[HTTP] 退出 remote/camcmd playmode: \(elapsed) ms, ResponseCode=\(response.header?.responseCode ?? 200), isSuccess=\(response.isSuccess)")
                } catch {
                    let elapsed = Int(Date().timeIntervalSince(start) * 1000)
                    lines.append("[HTTP] 退出 remote/camcmd playmode 失败（\(elapsed) ms）: \(Self.describe(error))")
                }
            } else {
                lines.append("[HTTP] 已跳过退出 camcmd playmode")
            }
            return lines
        }.value
        for line in result {
            append(line)
        }
    }

    // MARK: - NWConnection DTLS

    private func startNWDTLS(
        localPort: UInt16,
        remoteHost: String,
        remotePort: UInt16,
        snapshot: LiveViewSessionSnapshot,
        skipCertificatePin: Bool,
        timeout: TimeInterval
    ) async throws -> LiveViewProbeHandshakeSummary {
        guard let localNWPort = NWEndpoint.Port(rawValue: localPort),
              let remoteNWPort = NWEndpoint.Port(rawValue: remotePort) else {
            throw LiveViewProbeError.invalidPort
        }

        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tlsOptions.securityProtocolOptions, .DTLSv12)
        sec_protocol_options_set_max_tls_protocol_version(tlsOptions.securityProtocolOptions, .DTLSv12)

        let box = LiveViewProbeHandshakeBox()
        let networkQueue = self.networkQueue

        sec_protocol_options_set_verify_block(
            tlsOptions.securityProtocolOptions,
            { metadata, trust, complete in
                let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
                let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate] ?? []
                let leaf = chain.first
                let leafDER = leaf.map { SecCertificateCopyData($0) as Data }
                let fingerprint = leafDER.map { LumixLiveViewPinVerifier.sha256Fingerprint(of: $0) }
                let matches = fingerprint.map { $0 == snapshot.pinnedFingerprint }
                let subject = leaf.flatMap { SecCertificateCopySubjectSummary($0) as String? }

                let version = sec_protocol_metadata_get_negotiated_tls_protocol_version(metadata)
                let suite = sec_protocol_metadata_get_negotiated_tls_ciphersuite(metadata)
                box.recordCertificate(
                    fingerprintHex: fingerprint.map { Self.hexString($0) },
                    pinnedMatches: matches,
                    subject: subject
                )
                box.recordNegotiation(
                    tlsVersion: Self.describe(version),
                    cipherSuite: Self.describe(suite)
                )

                complete(skipCertificatePin || matches == true)
            },
            networkQueue
        )

        let parameters = NWParameters(dtls: tlsOptions, udp: NWProtocolUDP.Options())
        parameters.allowLocalEndpointReuse = false
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.any), port: localNWPort)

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
        self.connection = connection

        let timeoutWorkItem = DispatchWorkItem {
            box.resumeFailure(LiveViewProbeError.timeout("DTLS 握手超时（\(Int(timeout))s）"))
            connection.cancel()
        }

        do {
            let summary: LiveViewProbeHandshakeSummary = try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<LiveViewProbeHandshakeSummary, Error>) in
                box.install(continuation)

                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        box.resumeSuccess()
                    case .failed(let error):
                        box.resumeFailure(error)
                    case .cancelled:
                        box.resumeFailure(LiveViewProbeError.cancelled)
                    case .waiting(let error):
                        box.noteWaiting("waiting: \(Self.describe(error))")
                    default:
                        break
                    }
                }

                connection.start(queue: networkQueue)
                networkQueue.asyncAfter(deadline: .now() + timeout, execute: timeoutWorkItem)
            }
            timeoutWorkItem.cancel()
            for waiting in summary.waitingMessages {
                append("[DTLS] \(waiting)")
            }
            return summary
        } catch {
            timeoutWorkItem.cancel()
            connection.cancel()
            let summary = box.currentSummary()
            if summary.leafFingerprintHex != nil {
                append("[DTLS] 握手失败前已采集到证书/协商信息:")
                appendHandshakeSummary(summary)
            }
            throw error
        }
    }

    private func appendHandshakeSummary(_ summary: LiveViewProbeHandshakeSummary) {
        append("[DTLS] 协商版本: \(summary.tlsVersion ?? "未知")")
        append("[DTLS] 协商套件: \(summary.cipherSuite ?? "未知")")
        append("[DTLS] 叶证书 Subject: \(summary.subject ?? "未知")")
        append("[DTLS] 叶证书 SHA-256: \(summary.leafFingerprintHex ?? "未知")")
        if let matches = summary.pinnedMatches {
            append("[DTLS] 与 HTTPS pinnedFingerprint 一致: \(matches ? "是" : "否")")
        } else {
            append("[DTLS] 与 HTTPS pinnedFingerprint 一致: 无法比对（未拿到叶证书）")
        }
    }

    private func receivePackets(
        streamID: UUID,
        maxPackets: Int,
        maxSeconds: TimeInterval
    ) async throws -> LiveViewProbePacketStats {
        guard let connection else {
            throw LiveViewProbeError.cancelled
        }

        var reassembler = LumixLiveViewReassembler(streamID: streamID)
        var stats = LiveViewProbePacketStats()
        var firstPacketPreview: String?
        var frameSamples: [String] = []
        var jpegSOICount = 0
        var jpegEOICount = 0
        var orientationCounts: [String: Int] = [:]

        let deadline = Date().addingTimeInterval(maxSeconds)
        let deadlineWorkItem = DispatchWorkItem {
            connection.cancel()
        }
        networkQueue.asyncAfter(deadline: .now() + maxSeconds, execute: deadlineWorkItem)

        do {
            while stats.packetCount < maxPackets, Date() < deadline, !Task.isCancelled {
                let data = try await receiveOne(from: connection)
                guard let data, !data.isEmpty else { break }

                if firstPacketPreview == nil {
                    firstPacketPreview = Self.hexPreview(data, limit: 64)
                }

                stats.observe(data)
                packetCount = stats.packetCount

                if stats.packetCount == 1, let header = LumixLiveViewPacketHeader(data: data) {
                    append(
                        "[UDP] 首包头: totalsize=\(header.totalSize), seqno=\(header.sequenceNumber), "
                        + "dataflag=0x\(String(format: "%02X", header.dataFlag)), pts=\(header.pts), "
                        + "totaldatasize=\(header.totalDataSize), exheadersize=\(header.exHeaderSize), "
                        + "rotate=\(header.rawRotate.map { String($0) } ?? "nil")"
                    )
                }

                if let frame = reassembler.ingest(data) {
                    frameCount += 1
                    let hasSOI = frame.jpegData.count >= 2
                        && frame.jpegData[frame.jpegData.startIndex] == 0xFF
                        && frame.jpegData[frame.jpegData.startIndex + 1] == 0xD8
                    let hasEOI = frame.jpegData.count >= 2
                        && frame.jpegData[frame.jpegData.endIndex - 2] == 0xFF
                        && frame.jpegData[frame.jpegData.endIndex - 1] == 0xD9
                    if hasSOI { jpegSOICount += 1 }
                    if hasEOI { jpegEOICount += 1 }

                    let orientation = frame.orientation.rawValue
                    orientationCounts["\(orientation)°", default: 0] += 1
                    if frameSamples.count < 6 {
                        frameSamples.append(
                            "帧#\(frameCount): \(frame.jpegData.count) 字节, SOI=\(hasSOI), EOI=\(hasEOI), "
                            + "Q0.rotate=\(frame.rawRotate.map { String($0) } ?? "nil"), "
                            + "orientation=\(orientation)°, pts=\(frame.pts)"
                        )
                    }
                }
            }
        } catch {
            // 收包超时/连接取消都保留已统计到的数据，交给上层汇总。
            append("[UDP] 接收结束: \(Self.describe(error))")
        }

        deadlineWorkItem.cancel()

        if let firstPacketPreview {
            append("[UDP] 首包前 64 字节: \(firstPacketPreview)")
        }
        for sample in frameSamples {
            append("[UDP] \(sample)")
        }
        append("[UDP] JPEG SOI 通过 \(jpegSOICount)/\(frameCount)，EOI 通过 \(jpegEOICount)/\(frameCount)")
        if !orientationCounts.isEmpty {
            let distribution = orientationCounts
                .sorted { $0.key < $1.key }
                .map { "\($0.key)×\($0.value)" }
                .joined(separator: ", ")
            append("[UDP] orientation 分布: \(distribution)")
        }

        return stats
    }

    private func receiveOne(from connection: NWConnection) async throws -> Data? {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, Error>) in
            connection.receiveMessage { data, _, _, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: data)
                }
            }
        }
    }

    private func appendPacketStats(_ stats: LiveViewProbePacketStats) {
        append("[UDP] 包数: \(stats.packetCount)，总字节: \(stats.totalBytes)")
        if stats.packetCount > 0 {
            append("[UDP] 包长: min=\(stats.minimumLength), max=\(stats.maximumLength)")
        }
        let histogram = stats.lengthHistogram
            .sorted { lhs, rhs in
                if lhs.value == rhs.value { return lhs.key < rhs.key }
                return lhs.value > rhs.value
            }
            .prefix(12)
            .map { "\($0.key)B×\($0.value)" }
            .joined(separator: ", ")
        if !histogram.isEmpty {
            append("[UDP] 包长分布: \(histogram)")
        }
        append("[UDP] 首片(seqno=0,flag&1)=\(stats.fragmentStarts)，尾片(flag&2)=\(stats.fragmentEnds)，直通包=\(stats.passthroughPackets)")
        let fragmentCounts = stats.fragmentCountDistribution
            .sorted { $0.key < $1.key }
            .map { "\($0.key)片×\($0.value)" }
            .joined(separator: ", ")
        if !fragmentCounts.isEmpty {
            append("[UDP] 每帧分片数分布: \(fragmentCounts)")
        }
        let exHeaders = stats.exHeaderSizes
            .sorted { $0.key < $1.key }
            .map { "\($0.key)B×\($0.value)" }
            .joined(separator: ", ")
        if !exHeaders.isEmpty {
            append("[UDP] exheadersize 分布: \(exHeaders)")
        }
        let rotates = stats.rotateCounts
            .sorted { $0.key < $1.key }
            .map { "\($0.key)×\($0.value)" }
            .joined(separator: ", ")
        if !rotates.isEmpty {
            append("[UDP] 原始 rotate 字节分布: \(rotates)")
        }
    }

    // MARK: - BSD UDP 回退

    private nonisolated static func runBSDUDPFallback(
        localPort: UInt16,
        remoteHost: String,
        remotePort: UInt16
    ) -> String {
        #if canImport(Darwin)
        var lines: [String] = []
        let fd = socket(AF_INET, Int32(SOCK_DGRAM), 0)
        guard fd >= 0 else {
            return "[BSD] socket() 失败，errno=\(errno)"
        }
        defer { close(fd) }

        var local = sockaddr_in()
        local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        local.sin_family = sa_family_t(AF_INET)
        local.sin_port = localPort.bigEndian
        local.sin_addr = in_addr(s_addr: INADDR_ANY)

        let bindResult = withUnsafePointer(to: &local) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            return "[BSD] bind(\(localPort)) 失败，errno=\(errno)"
        }

        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var remote = sockaddr_in()
        remote.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        remote.sin_family = sa_family_t(AF_INET)
        remote.sin_port = remotePort.bigEndian
        guard inet_pton(AF_INET, remoteHost, &remote.sin_addr) == 1 else {
            return "[BSD] 无法解析远端地址 \(remoteHost)"
        }

        var hello = makeDTLSClientHello(cookie: nil)
        if !sendDTLS(hello, fd: fd, remote: &remote) {
            lines.append("[BSD] 发送 ClientHello 失败，errno=\(errno)")
            return lines.joined(separator: "\n")
        }
        lines.append("[BSD] 已向 \(remoteHost):\(remotePort) 发送最小 DTLS 1.2 ClientHello（本地 \(localPort)）")

        var buffer = [UInt8](repeating: 0, count: 4096)
        var source = sockaddr_storage()
        var sourceLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let received = buffer.withUnsafeMutableBytes { rawBuffer in
            withUnsafeMutablePointer(to: &source) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(
                        fd,
                        rawBuffer.baseAddress,
                        rawBuffer.count,
                        0,
                        $0,
                        &sourceLength
                    )
                }
            }
        }

        guard received > 0 else {
            lines.append("[BSD] 2s 内未收到相机回包，errno=\(errno)")
            return lines.joined(separator: "\n")
        }

        let sourceText = describeSockaddr(source)
        lines.append("[BSD] 收到 \(received) 字节，相机真实源地址: \(sourceText)")
        lines.append("[BSD] 回包首 32 字节: \(hexPreview(Data(buffer.prefix(received)), limit: 32))")

        if received >= 14, buffer[0] == 22 {
            let handshakeType = buffer[13]
            switch handshakeType {
            case 2:
                if let suite = serverHelloCipherSuite(buffer: buffer, length: received) {
                    lines.append("[BSD] ServerHello cipher suite: 0x\(String(format: "%04X", suite))")
                }
            case 3:
                if let cookie = helloVerifyCookie(buffer: buffer, length: received) {
                    lines.append("[BSD] HelloVerifyRequest cookie: \(hexPreview(cookie, limit: 32))")
                    hello = makeDTLSClientHello(cookie: cookie)
                    if sendDTLS(hello, fd: fd, remote: &remote) {
                        sourceLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
                        let second = buffer.withUnsafeMutableBytes { rawBuffer in
                            withUnsafeMutablePointer(to: &source) { pointer in
                                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                    recvfrom(
                                        fd,
                                        rawBuffer.baseAddress,
                                        rawBuffer.count,
                                        0,
                                        $0,
                                        &sourceLength
                                    )
                                }
                            }
                        }
                        if second > 0 {
                            lines.append("[BSD] 带 cookie 重发后收到 \(second) 字节，源地址: \(describeSockaddr(source))")
                            if second >= 14, buffer[0] == 22, buffer[13] == 2,
                               let suite = serverHelloCipherSuite(buffer: buffer, length: second) {
                                lines.append("[BSD] ServerHello cipher suite: 0x\(String(format: "%04X", suite))")
                            }
                        } else {
                            lines.append("[BSD] 带 cookie 重发后未收到回包，errno=\(errno)")
                        }
                    }
                }
            default:
                lines.append("[BSD] 首个握手消息类型: \(handshakeType)")
            }
        }

        return lines.joined(separator: "\n")
        #else
        return "[BSD] 当前平台不支持 Darwin socket。"
        #endif
    }

    #if canImport(Darwin)
    private nonisolated static func sendDTLS(
        _ data: Data,
        fd: Int32,
        remote: inout sockaddr_in
    ) -> Bool {
        let sent = data.withUnsafeBytes { rawBuffer in
            withUnsafePointer(to: &remote) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(
                        fd,
                        rawBuffer.baseAddress,
                        rawBuffer.count,
                        0,
                        $0,
                        socklen_t(MemoryLayout<sockaddr_in>.size)
                    )
                }
            }
        }
        return sent == data.count
    }

    private nonisolated static func describeSockaddr(_ storage: sockaddr_storage) -> String {
        var storage = storage
        guard storage.ss_family == sa_family_t(AF_INET) else {
            return "非 IPv4 地址"
        }
        return withUnsafePointer(to: &storage) { pointer in
            pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sinPointer in
                let sin = sinPointer.pointee
                var address = sin.sin_addr
                var host = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                _ = withUnsafePointer(to: &address) { addressPointer in
                    inet_ntop(AF_INET, addressPointer, &host, socklen_t(INET_ADDRSTRLEN))
                }
                return "\(String(cString: host)):\(UInt16(bigEndian: sin.sin_port))"
            }
        }
    }

    private nonisolated static func helloVerifyCookie(buffer: [UInt8], length: Int) -> Data? {
        // DTLS record header 13 + handshake header 12 + server_version 2 + cookie_length 1。
        let cookieLengthOffset = 13 + 12 + 2
        guard cookieLengthOffset < length else { return nil }
        let cookieLength = Int(buffer[cookieLengthOffset])
        let start = cookieLengthOffset + 1
        guard start + cookieLength <= length else { return nil }
        return Data(buffer[start..<(start + cookieLength)])
    }

    private nonisolated static func serverHelloCipherSuite(buffer: [UInt8], length: Int) -> UInt16? {
        var index = 13 + 12 + 2 + 32
        guard index < length else { return nil }
        let sessionIDLength = Int(buffer[index])
        index += 1 + sessionIDLength
        guard index < length else { return nil }
        let cookieLength = Int(buffer[index])
        index += 1 + cookieLength
        guard index + 2 <= length else { return nil }
        return UInt16(buffer[index]) << 8 | UInt16(buffer[index + 1])
    }

    private nonisolated static func makeDTLSClientHello(cookie: Data?) -> Data {
        var body = Data()
        body.append(contentsOf: [0xFE, 0xFD]) // DTLS 1.2
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<32 {
            body.append(UInt8.random(in: 0...255, using: &generator))
        }
        body.append(0x00) // session_id

        let cookieBytes = cookie ?? Data()
        body.append(UInt8(cookieBytes.count))
        body.append(cookieBytes)

        // 覆盖相机候选套件中的 GCM / CBC 代表项，先拿到 ServerHello 即可。
        let cipherSuites: [UInt16] = [
            0xC02F, 0xC030, 0xC02B, 0xC02C,
            0x009C, 0x003C, 0x002F
        ]
        body.append(UInt16(cipherSuites.count * 2).bigEndianBytes)
        for suite in cipherSuites {
            body.append(suite.bigEndianBytes)
        }
        body.append(contentsOf: [0x01, 0x00]) // compression: null

        var extensions = Data()
        extensions.append(contentsOf: [0x00, 0x0A, 0x00, 0x06, 0x00, 0x04, 0x00, 0x17, 0x00, 0x18])
        extensions.append(contentsOf: [0x00, 0x0B, 0x00, 0x02, 0x01, 0x00])
        extensions.append(contentsOf: [0x00, 0x0D, 0x00, 0x08, 0x00, 0x06, 0x04, 0x03, 0x04, 0x01, 0x05, 0x03])
        extensions.append(contentsOf: [0x00, 0x17, 0x00, 0x00])
        body.append(UInt16(extensions.count).bigEndianBytes)
        body.append(extensions)

        var handshake = Data()
        handshake.append(0x01) // client_hello
        handshake.append(contentsOf: bigEndian24(body.count))
        handshake.append(contentsOf: [0x00, 0x00]) // message_seq
        handshake.append(contentsOf: [0x00, 0x00, 0x00]) // fragment_offset
        handshake.append(contentsOf: bigEndian24(body.count))
        handshake.append(body)

        var record = Data()
        record.append(22) // handshake
        record.append(contentsOf: [0xFE, 0xFD])
        record.append(contentsOf: [0x00, 0x00]) // epoch
        record.append(contentsOf: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00]) // sequence_number
        record.append(UInt16(handshake.count).bigEndianBytes)
        record.append(handshake)
        return record
    }

    private nonisolated static func bigEndian24(_ value: Int) -> [UInt8] {
        [
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF)
        ]
    }
    #endif

    // MARK: - 工具

    private func timed<T>(
        _ label: String,
        operation: () async throws -> T
    ) async throws -> T {
        let start = Date()
        do {
            let value = try await operation()
            let elapsed = Int(Date().timeIntervalSince(start) * 1000)
            append("[HTTP] \(label): \(elapsed) ms")
            return value
        } catch {
            let elapsed = Int(Date().timeIntervalSince(start) * 1000)
            append("[HTTP] \(label) 失败（\(elapsed) ms）: \(Self.describe(error))")
            throw error
        }
    }

    private func append(_ line: String) {
        logText += line + "\n"
    }

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    private nonisolated static func hexString(_ data: Data) -> String {
        guard !data.isEmpty else { return "(空)" }
        return data.map { String(format: "%02X", $0) }.joined()
    }

    private nonisolated static func hexPreview(_ data: Data, limit: Int) -> String {
        let prefix = data.prefix(limit)
        let hex = prefix.map { String(format: "%02X", $0) }.joined(separator: " ")
        return data.count > limit ? "\(hex) …" : hex
    }

    private nonisolated static func describe(_ error: Error) -> String {
        if let probeError = error as? LiveViewProbeError {
            return probeError.localizedDescription
        }
        if let cameraError = error as? CameraHTTPError {
            return cameraError.localizedDescription
        }
        return error.localizedDescription
    }

    private nonisolated static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }
        if let probeError = error as? LiveViewProbeError,
           case .cancelled = probeError {
            return true
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return true
        }
        return false
    }

    private nonisolated static func describe(_ version: tls_protocol_version_t) -> String {
        switch version {
        case .TLSv10:
            return "TLS 1.0"
        case .TLSv11:
            return "TLS 1.1"
        case .TLSv12:
            return "TLS 1.2"
        case .TLSv13:
            return "TLS 1.3"
        case .DTLSv10:
            return "DTLS 1.0"
        case .DTLSv12:
            return "DTLS 1.2"
        default:
            return "unknown(\(version.rawValue))"
        }
    }

    private nonisolated static func describe(_ suite: tls_ciphersuite_t) -> String {
        "0x\(String(format: "%04X", suite.rawValue)) / \(String(describing: suite))"
    }
}

private extension UInt16 {
    var bigEndianBytes: Data {
        Data([
            UInt8((self >> 8) & 0xFF),
            UInt8(self & 0xFF)
        ])
    }
}
#endif
