import CoreGraphics
import ImageIO
import XCTest
@testable import LumixGeo

final class LumixCodecTests: XCTestCase {
    func testPadProducesLengthPrefixedFFBlock() {
        let raw = Data((0...15).map(UInt8.init))
        XCTAssertEqual(
            LumixHandshakeCodec.pad(raw),
            Data(hex: "10 00 01 02 03 04 05 06 07 08 09 0A 0B 0C 0D 0E 0F FF FF FF")
        )
    }

    func testPadInsertsZeroPaddingBeforeFFTerminator() {
        let raw = Data((0...14).map(UInt8.init))
        XCTAssertEqual(
            LumixHandshakeCodec.pad(raw),
            Data(hex: "0F 00 01 02 03 04 05 06 07 08 09 0A 0B 0C 0D 0E 00 FF FF FF")
        )
    }

    func testXORTransformMatchesLumixBlockReversal() throws {
        let raw = Data((0...15).map(UInt8.init))
        let key = Data([0x01, 0x02, 0x03, 0x04])
        let encoded = try LumixHandshakeCodec.encode(raw, key: key)
        XCTAssertEqual(
            encoded,
            Data(hex: "03 03 03 14 07 07 07 07 0B 0B 0B 03 0F 0F 0F 0F FE FD FC 0B")
        )
    }

    func testAppInfoIsFixed32ByteZeroPaddedASCII() {
        let data = LumixHandshakeCodec.appInfo()
        XCTAssertEqual(data.count, 32)
        XCTAssertEqual(
            String(data: data.prefix(28), encoding: .ascii),
            "LUMIX LUT Creators APP 3.1.0"
        )
        XCTAssertEqual(Array(data.suffix(4)), [0x00, 0x00, 0x00, 0x00])
    }

    func testGPSPacketMatches16ByteLittleEndianLayout() {
        let packet = LumixGPSPacket(
            unixTimestamp: 1_796_548_110,
            latitude: 31.230416,
            longitude: 121.473701,
            altitude: 12.9
        )

        XCTAssertEqual(packet.gpsEpochSeconds, 1_480_583_310)
        XCTAssertEqual(
            packet.encoded,
            Data(hex: "8E E8 3F 58 20 62 9D 12 72 6A 67 48 0C 00 41 00")
        )
    }

    func testGPSPacketDecodeRoundTrip() {
        let packet = LumixGPSPacket(
            unixTimestamp: 1_796_548_110,
            latitude: -31.230416,
            longitude: 121.473701,
            altitude: -12.9
        )
        let decoded = LumixGPSPacket.decode(packet.encoded)
        XCTAssertEqual(decoded, packet)
        XCTAssertEqual(decoded?.status, 0x41)
        XCTAssertEqual(decoded?.reserved, 0x00)
    }

    func testGPSPacketRejectsWrongLength() {
        XCTAssertNil(LumixGPSPacket.decode(Data(repeating: 0, count: 15)))
    }

    func testGPSPacketHandlesNonFiniteValuesWithoutTrapping() {
        let packet = LumixGPSPacket(
            unixTimestamp: .nan,
            latitude: .nan,
            longitude: .infinity,
            altitude: .nan
        )

        XCTAssertEqual(packet.gpsEpochSeconds, 0)
        XCTAssertEqual(packet.latitudeE7, 0)
        XCTAssertEqual(packet.longitudeE7, 0)
        XCTAssertEqual(packet.altitudeMeters, 0)
        XCTAssertEqual(packet.status, 0x41)
    }

    func testTimePacketUsesBigEndianYearAndOffset() {
        let timeZone = TimeZone(secondsFromGMT: 8 * 60 * 60)!
        let packet = LumixTimePacket(
            date: Date(timeIntervalSince1970: 1_796_548_110),
            timeZone: timeZone
        )

        XCTAssertEqual(
            packet.encoded,
            Data(hex: "07 EA 0C 06 09 08 1E 01 E0 00")
        )
        XCTAssertEqual(LumixTimePacket.decode(packet.encoded), packet)
    }

    func testTimePacketStoresRawOffsetAndSeparateDaylightSavingFlag() {
        let timeZone = TimeZone(identifier: "America/New_York")!
        let packet = LumixTimePacket(
            date: Date(timeIntervalSince1970: 1_782_907_200),
            timeZone: timeZone
        )

        XCTAssertEqual(packet.timeZoneOffsetMinutes, -300)
        XCTAssertTrue(packet.daylightSaving)
        XCTAssertEqual(
            packet.encoded,
            Data(hex: "07 EA 07 01 0C 00 00 FE D4 01")
        )
    }

    func testDecodersRespectDataSliceStartIndex() throws {
        let gpsBytes = Data(hex: "8E E8 3F 58 20 62 9D 12 72 6A 67 48 0C 00 41 00")
        let timeBytes = Data(hex: "07 EA 0C 06 09 08 1E 01 E0 00")
        let gpsSlice = (Data([0xFF]) + gpsBytes)[1...]
        let timeSlice = (Data([0xFF]) + timeBytes)[1...]
        let padded = LumixHandshakeCodec.pad(Data((0...15).map(UInt8.init)))
        let paddedSlice = (Data([0xFF]) + padded)[1...]
        let keySlice = (Data([0xAA, 0x01, 0x02, 0x03, 0x04]))[1...]

        XCTAssertEqual(
            LumixGPSPacket.decode(gpsSlice)?.encoded,
            gpsBytes
        )
        XCTAssertEqual(
            LumixTimePacket.decode(timeSlice)?.encoded,
            timeBytes
        )
        XCTAssertEqual(
            try LumixHandshakeCodec.xorTransform(paddedSlice, key: keySlice),
            Data(hex: "03 03 03 14 07 07 07 07 0B 0B 0B 03 0F 0F 0F 0F FE FD FC 0B")
        )
    }

    // MARK: - v1.0：Wi-Fi 密码解密 / 证书指纹 / 快门指令 / 相册请求拆分

    func testWiFiPasswordDecodeRoundTrip() throws {
        let key = Data([0x01, 0x02, 0x03, 0x04])
        let password = "LUMIX-S9-test"
        let encoded = try LumixHandshakeCodec.encode(Data(password.utf8), key: key)

        XCTAssertEqual(
            try LumixHandshakeCodec.decodeWiFiPassword(encoded, key: key),
            password
        )
        XCTAssertEqual(
            try LumixHandshakeCodec.decode(encoded, key: key),
            LumixHandshakeCodec.pad(Data(password.utf8))
        )
    }

    func testWiFiPasswordDecodeRejectsMalformedLengthPrefix() throws {
        let key = Data([0x0A, 0x0B, 0x0C, 0x0D])
        var encoded = try LumixHandshakeCodec.encode(Data("short".utf8), key: key)
        // 解密后的长度前缀位于 enc[3]（块内逆序），改大以模拟畸形载荷。
        encoded[3] = 0xFF

        XCTAssertThrowsError(
            try LumixHandshakeCodec.decodePayload(encoded, key: key)
        ) { error in
            XCTAssertEqual(
                error as? LumixCodecError,
                .invalidPayloadLength
            )
        }
    }

    func testDecodeRejectsInvalidKeyAndBlockLength() {
        XCTAssertThrowsError(
            try LumixHandshakeCodec.decode(Data(repeating: 0, count: 4), key: Data([0x01]))
        )
        XCTAssertThrowsError(
            try LumixHandshakeCodec.decode(
                Data(repeating: 0, count: 5),
                key: Data([0x01, 0x02, 0x03, 0x04])
            )
        )
    }

    func testCertFingerprintHexParsing() throws {
        let expected = Data((0..<32).map { UInt8($0) })
        let plain = expected.map { String(format: "%02x", $0) }.joined()
        let coloned = stride(from: 0, to: 32, by: 1)
            .map { String(format: "%02X", $0) }
            .joined(separator: ":")

        XCTAssertEqual(
            try LumixHandshakeCodec.parseCertificateFingerprint(plain),
            expected
        )
        XCTAssertEqual(
            try LumixHandshakeCodec.parseCertificateFingerprint(coloned),
            expected
        )
        XCTAssertEqual(
            try LumixHandshakeCodec.parseCertificateFingerprint(plain.uppercased()),
            expected
        )
    }

    func testCertFingerprintRejectsInvalidInput() {
        XCTAssertThrowsError(
            try LumixHandshakeCodec.parseCertificateFingerprint("00:11")
        )
        XCTAssertThrowsError(
            try LumixHandshakeCodec.parseCertificateFingerprint(
                String(repeating: "z", count: 64)
            )
        )
    }

    func testSDCardSlotsParsing() {
        let slots = LumixControlParser.parseSDCardSlots("SD1,1,SD2,0")
        XCTAssertEqual(slots.count, 2)
        XCTAssertEqual(slots[0], LumixSDCardSlot(name: "SD1", isInserted: true))
        XCTAssertEqual(slots[1], LumixSDCardSlot(name: "SD2", isInserted: false))
        XCTAssertTrue(LumixControlParser.parseSDCardSlots("SD1,1,SD2").isEmpty)
    }

    func testShutterCommandRawValues() {
        XCTAssertEqual(LumixShutterCommand.armStep1.rawValue, 0x01)
        XCTAssertEqual(LumixShutterCommand.armStep2.rawValue, 0x02)
        XCTAssertEqual(LumixShutterCommand.disarm.rawValue, 0x03)
        XCTAssertEqual(LumixShutterCommand.shutterPress.rawValue, 0x04)
        XCTAssertEqual(LumixShutterCommand.shutterRelease.rawValue, 0x05)
        XCTAssertEqual(LumixShutterCommand.videoPress.rawValue, 0x06)
        XCTAssertEqual(LumixShutterCommand.videoRelease.rawValue, 0x07)
    }

    func testShutterStateMachineArmedFlags() {
        XCTAssertTrue(ShutterRemoteState.armed.isArmed)
        XCTAssertTrue(ShutterRemoteState.pressingShutter.isArmed)
        XCTAssertTrue(ShutterRemoteState.bulbLocked.isArmed)
        XCTAssertFalse(ShutterRemoteState.idle.isArmed)
        XCTAssertFalse(ShutterRemoteState.armingStep1.isArmed)
        XCTAssertFalse(ShutterRemoteState.disarming.isArmed)
        XCTAssertFalse(ShutterRemoteState.error("x").isArmed)
    }

    func testInAppWiFiSuppressesAutoYield() {
        XCTAssertFalse(WiFiWorkflowState.idle.suppressesAutoYield)
        XCTAssertTrue(WiFiWorkflowState.connectingInApp.suppressesAutoYield)
        XCTAssertTrue(WiFiWorkflowState.connectedInApp.suppressesAutoYield)

        // `.idle` 下收到 AP_STATE=0x01 照常让出。
        XCTAssertTrue(
            WiFiWorkflowState.shouldAutoYield(
                wifiWorkflow: .idle,
                apState: 0x01,
                autoYieldEnabled: true,
                syncEnabled: true,
                isAlreadyYielding: false,
                isInAppSessionAlive: false
            )
        )
        // App 内建链 / 已连接期间必须抑制 15 分钟自动让出。
        XCTAssertFalse(
            WiFiWorkflowState.shouldAutoYield(
                wifiWorkflow: .connectingInApp,
                apState: 0x01,
                autoYieldEnabled: true,
                syncEnabled: true,
                isAlreadyYielding: false,
                isInAppSessionAlive: false
            )
        )
        XCTAssertFalse(
            WiFiWorkflowState.shouldAutoYield(
                wifiWorkflow: .connectedInApp,
                apState: 0x01,
                autoYieldEnabled: true,
                syncEnabled: true,
                isAlreadyYielding: false,
                isInAppSessionAlive: false
            )
        )
        // 其他 AP_STATE / 关闭开关 / 已在让出中均不重复触发。
        XCTAssertFalse(
            WiFiWorkflowState.shouldAutoYield(
                wifiWorkflow: .idle,
                apState: 0x05,
                autoYieldEnabled: true,
                syncEnabled: true,
                isAlreadyYielding: false,
                isInAppSessionAlive: false
            )
        )
        XCTAssertFalse(
            WiFiWorkflowState.shouldAutoYield(
                wifiWorkflow: .idle,
                apState: 0x01,
                autoYieldEnabled: false,
                syncEnabled: true,
                isAlreadyYielding: false,
                isInAppSessionAlive: false
            )
        )
        XCTAssertFalse(
            WiFiWorkflowState.shouldAutoYield(
                wifiWorkflow: .idle,
                apState: 0x01,
                autoYieldEnabled: true,
                syncEnabled: true,
                isAlreadyYielding: true,
                isInAppSessionAlive: false
            )
        )
    }

    /// 回归防护：`GeoSyncCoordinator.bleManager(_:didReceiveAPState:)` 曾把守卫写成
    /// `guard !shouldAutoYield(...) else { return }`，语义完全颠倒 —— 判定「不该让出」时反而
    /// 执行了 15 分钟让出，导致用户点击「连接相机相册」后 BLE 被自己断开（真机日志 2026-12-08）。
    /// 这里固化语义：`.connectingInApp` / `.connectedInApp` 下任何 AP_STATE 都不得让出。
    func testInAppWiFiNeverYieldsForAnyAPState() {
        for workflow in [WiFiWorkflowState.connectingInApp, .connectedInApp] {
            for apState in UInt8.min...UInt8.max {
                XCTAssertFalse(
                    WiFiWorkflowState.shouldAutoYield(
                        wifiWorkflow: workflow,
                        apState: apState,
                        autoYieldEnabled: true,
                        syncEnabled: true,
                        isAlreadyYielding: false,
                        isInAppSessionAlive: false
                    ),
                    "\(workflow) 下 AP_STATE=0x\(String(format: "%02X", apState)) 不应触发让出"
                )
            }
        }
    }

    /// 回归防护：`.idle`（机身侧开启 Wi-Fi）必须仍然按原策略让出，不能被上面的修复误伤。
    func testIdleWiFiStillYieldsWhenCameraEnablesAP() {
        XCTAssertTrue(
            WiFiWorkflowState.shouldAutoYield(
                wifiWorkflow: .idle,
                apState: 0x01,
                autoYieldEnabled: true,
                syncEnabled: true,
                isAlreadyYielding: false,
                isInAppSessionAlive: false
            )
        )
    }

    /// 回归防护：BLE 短暂抖动会把 `wifiWorkflow` 重置为 `.idle`，但 App 内 Wi-Fi 会话仍存活。
    /// 此时收到 `AP_STATE=0x01` 不得触发 15 分钟自动让出；会话结束后仍按原策略让出。
    func testAliveInAppSessionSuppressesAutoYieldAfterBLEJitter() {
        XCTAssertFalse(
            WiFiWorkflowState.shouldAutoYield(
                wifiWorkflow: .idle,
                apState: 0x01,
                autoYieldEnabled: true,
                syncEnabled: true,
                isAlreadyYielding: false,
                isInAppSessionAlive: true
            ),
            "BLE 抖动导致 .idle 但 App 内 Wi-Fi 会话存活时不应触发自动让出"
        )
        XCTAssertTrue(
            WiFiWorkflowState.shouldAutoYield(
                wifiWorkflow: .idle,
                apState: 0x01,
                autoYieldEnabled: true,
                syncEnabled: true,
                isAlreadyYielding: false,
                isInAppSessionAlive: false
            ),
            "App 内 Wi-Fi 会话已结束时应恢复原有自动让出策略"
        )
    }

    /// 回归防护：`LumixShutterCommand.hexText` 自带 `0x` 前缀，日志拼接不得重复成 `0x0x01`。
    func testShutterCommandHexTextHasSinglePrefix() {
        for command in LumixShutterCommand.allCases {
            XCTAssertTrue(command.hexText.hasPrefix("0x"))
            XCTAssertFalse(command.hexText.hasPrefix("0x0x"))
            XCTAssertEqual(command.hexText.count, 4)
        }
    }

    // MARK: - 快门状态机（注入 Mock 传输层）

    @MainActor
    private final class MockShutterTransport: ShutterCommandTransport {
        var isReady = true
        var isShutterSupported = true
        var shutterCommandProperties: String? = "W"
        /// 记录已发送指令序列（用于验证 [0x01] -> [0x02] 与 Bulb 退出顺序）。
        var sentCommands: [LumixShutterCommand] = []
        var shouldFail = false

        @discardableResult
        func sendShutterCommand(
            _ command: LumixShutterCommand,
            completion: @escaping (Result<Void, Error>) -> Void
        ) -> Bool {
            sentCommands.append(command)
            if shouldFail {
                completion(.failure(LumixBLEError.notReady))
            } else {
                completion(.success(()))
            }
            return true
        }
    }

    @MainActor
    private func makeControlService(
        transport: MockShutterTransport
    ) -> CameraControlService {
        CameraControlService(
            transport: transport,
            eventLog: EventLogStore(defaults: makeIsolatedDefaults())
        )
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "lumixgeo.tests.\(UUID().uuidString)"
        return UserDefaults(suiteName: suiteName) ?? .standard
    }

    @MainActor
    func testShutterStateMachineGuardsAndExitCleanup() async throws {
        let transport = MockShutterTransport()
        let service = makeControlService(transport: transport)

        // 1. 武装：[0x01] -> 收到 0x00 -> [0x02] -> 收到 0x00 -> armed。
        service.arm()
        XCTAssertEqual(service.state, .armingStep1)
        XCTAssertEqual(transport.sentCommands, [.armStep1])

        service.handleShutterActionResult(0x00)
        XCTAssertEqual(service.state, .armingStep2)
        XCTAssertEqual(transport.sentCommands, [.armStep1, .armStep2])

        service.handleShutterActionResult(0x00)
        XCTAssertEqual(service.state, .armed)
        XCTAssertTrue(service.state.isArmed)

        // 2. 按下 / Bulb 锁定：保持 [0x04] 不释放。
        service.pressShutter()
        XCTAssertEqual(service.state, .pressingShutter)
        XCTAssertTrue(service.isShutterHeld)
        XCTAssertEqual(transport.sentCommands.last, .shutterPress)

        service.lockBulb()
        XCTAssertEqual(service.state, .bulbLocked)
        XCTAssertTrue(service.isBulbLocked)
        XCTAssertNotNil(service.bulbLockedSince)

        // 3. Bulb 锁定退出：必须先发 [0x05]，延时 400ms 后再发 [0x03]。
        transport.sentCommands.removeAll()
        service.disarmIfNeeded()
        XCTAssertEqual(service.state, .disarming)
        XCTAssertFalse(service.isShutterHeld)
        XCTAssertFalse(service.isBulbLocked)
        XCTAssertEqual(transport.sentCommands, [.shutterRelease])

        // 400ms 退避期间不应提前发出 [0x03]。
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(
            transport.sentCommands,
            [.shutterRelease],
            "[0x03] 不应在 400ms 退避窗口内提前发送"
        )

        try await Task.sleep(nanoseconds: 450_000_000)
        XCTAssertEqual(transport.sentCommands, [.shutterRelease, .disarm])
        XCTAssertEqual(service.state, .idle)
    }

    @MainActor
    func testShutterStateMachineRejectsNonZeroArmResult() {
        let transport = MockShutterTransport()
        let service = makeControlService(transport: transport)

        service.arm()
        XCTAssertEqual(service.state, .armingStep1)

        // 非 0 结果：进入 error 且不再发送第 2 步。
        service.handleShutterActionResult(0x01)
        XCTAssertFalse(service.state.isArmed)
        XCTAssertEqual(transport.sentCommands, [.armStep1])
        if case .error = service.state {
            // 期望
        } else {
            XCTFail("相机拒绝武装后应进入 error 状态，实际为 \(service.state)")
        }

        // error 态下忽略后续 ACK。
        service.handleShutterActionResult(0x00)
        XCTAssertEqual(transport.sentCommands, [.armStep1])
    }

    @MainActor
    func testShutterStateMachineGuardsWithoutCharacteristic() {
        let transport = MockShutterTransport()
        transport.isShutterSupported = false
        let service = makeControlService(transport: transport)

        service.arm()
        XCTAssertTrue(transport.sentCommands.isEmpty)
        if case .error = service.state {
            // 期望
        } else {
            XCTFail("缺少快门特征时应进入 error 状态")
        }
    }

    @MainActor
    func testShutterStateMachineResetsOnDisconnect() {
        let transport = MockShutterTransport()
        let service = makeControlService(transport: transport)

        service.arm()
        service.handleShutterActionResult(0x00)
        service.handleShutterActionResult(0x00)
        service.pressShutter()
        service.lockBulb()
        XCTAssertTrue(service.isBulbLocked)

        // 断连兜底：强制清空快门保持态，避免相机侧卡死。
        service.handleConnectionStateChange(.waitingForCamera)
        XCTAssertEqual(service.state, .idle)
        XCTAssertFalse(service.isShutterHeld)
        XCTAssertFalse(service.isBulbLocked)
        XCTAssertNil(service.bulbLockedSince)
    }

    @MainActor
    func testShutterPressThrottlingDoesNotMutateState() {
        let transport = MockShutterTransport()
        let service = makeControlService(transport: transport)

        service.arm()
        service.handleShutterActionResult(0x00)
        service.handleShutterActionResult(0x00)
        transport.sentCommands.removeAll()

        // 首次按下正常发送。
        service.pressShutter()
        XCTAssertEqual(transport.sentCommands.filter { $0 == .shutterPress }.count, 1)
        service.releaseShutter()

        // 80ms 内的重复按下被节流丢弃：既不发指令，也不应留下「已按下」假象。
        service.pressShutter()
        XCTAssertEqual(
            transport.sentCommands.filter { $0 == .shutterPress }.count,
            1,
            "节流窗口内的重复按下不应发送指令"
        )
        XCTAssertFalse(service.isShutterHeld)

        // 松开类指令永不节流，避免相机快门卡在按下态。
        XCTAssertTrue(
            transport.sentCommands.contains(.shutterRelease),
            "松开指令不得被节流丢弃"
        )
    }

    @MainActor
    func testShutterArmingHandshakeIsNeverThrottled() {
        let transport = MockShutterTransport()
        let service = makeControlService(transport: transport)

        // DC-S9 实测 ACK 约 60ms 返回：[0x02] 必须在 80ms 节流窗口内照常发出。
        service.arm()
        service.handleShutterActionResult(0x00)
        XCTAssertEqual(
            transport.sentCommands,
            [.armStep1, .armStep2],
            "武装握手 [0x01] -> [0x02] 不得被节流吞掉"
        )
    }

    @MainActor
    func testShutterDisarmWithoutHeldStateSendsDisarmDirectly() {
        let transport = MockShutterTransport()
        let service = makeControlService(transport: transport)

        service.arm()
        service.handleShutterActionResult(0x00)
        service.handleShutterActionResult(0x00)
        XCTAssertEqual(service.state, .armed)

        transport.sentCommands.removeAll()
        service.disarmIfNeeded()
        // 未按住快门时直接发 [0x03]，无需 [0x05] 退避。
        XCTAssertEqual(transport.sentCommands, [.disarm])
        XCTAssertEqual(service.state, .idle)
    }

    func testGallerySplitDownloadRequests() {
        let rawJPEG = CameraGalleryItem(
            imageID: "IMG_0001",
            fileName: "P1000001.RW2",
            type: CameraMediaType.rawPlusJPEG.rawValue,
            fileSize: 1024,
            rating: nil,
            date: nil,
            burstCount: nil,
            burstType: nil,
            burstID: nil,
            thumbnailCategory: nil
        )
        let split = rawJPEG.downloadRequests()
        XCTAssertEqual(split.map(\.type), [.raw, .jpeg])
        XCTAssertTrue(split.allSatisfy { $0.imageSize == .original })

        let compressedJPEG = rawJPEG.downloadRequests(preferredJPEGSize: .compressed)
        XCTAssertEqual(compressedJPEG.first(where: { $0.type == .jpeg })?.imageSize, .compressed)
        XCTAssertEqual(compressedJPEG.first(where: { $0.type == .raw })?.imageSize, .original)

        let rawHEIF = CameraGalleryItem(
            imageID: "IMG_0002",
            fileName: nil,
            type: CameraMediaType.rawPlusHEIF.rawValue,
            fileSize: nil,
            rating: nil,
            date: nil,
            burstCount: nil,
            burstType: nil,
            burstID: nil,
            thumbnailCategory: nil
        )
        XCTAssertEqual(
            rawHEIF.downloadRequests(preferredJPEGSize: .compressed).map(\.type),
            [.raw, .heif]
        )

        let video = CameraGalleryItem(
            imageID: "IMG_0003",
            fileName: "P1000003.MP4",
            type: CameraMediaType.mp4.rawValue,
            fileSize: 32 * 1024 * 1024,
            rating: nil,
            date: nil,
            burstCount: nil,
            burstType: nil,
            burstID: nil,
            thumbnailCategory: nil
        )
        let videoRequests = video.downloadRequests(preferredJPEGSize: .compressed)
        XCTAssertEqual(videoRequests.count, 1)
        XCTAssertEqual(videoRequests[0].imageSize, .original)
    }

    @MainActor
    func testVideoToggleSendsPressThenReleaseAndResetsOnDisarm() async throws {
        let transport = MockShutterTransport()
        let service = makeControlService(transport: transport)

        service.arm()
        service.handleShutterActionResult(0x00)
        service.handleShutterActionResult(0x00)
        transport.sentCommands.removeAll()

        // 单击录像键应依次发出 [0x06]（按下）与 [0x07]（松开）。
        service.toggleVideo()
        XCTAssertTrue(service.isVideoHeld)
        XCTAssertEqual(transport.sentCommands, [.videoPress])

        try await Task.sleep(nanoseconds: 160_000_000)
        XCTAssertFalse(service.isVideoHeld)
        XCTAssertTrue(service.isRecording)
        XCTAssertEqual(transport.sentCommands, [.videoPress, .videoRelease])

        // 若在录像按键仍按下时退出页面，必须先补发 [0x07] 再发 [0x03]。
        service.pressVideo()
        XCTAssertTrue(service.isVideoHeld)
        // 清掉按下指令后只观察解除武装的收尾序列：[0x07] 必须先于 [0x03]。
        transport.sentCommands.removeAll()
        service.disarmIfNeeded()
        XCTAssertFalse(service.isVideoHeld)
        XCTAssertFalse(service.isRecording)
        XCTAssertEqual(transport.sentCommands, [.videoRelease])

        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(transport.sentCommands, [.videoRelease, .disarm])
        XCTAssertEqual(service.state, .idle)
    }

    func testCurrentSDResponseDecodesResult() throws {
        let okJSON = Data(#"{"Header":{"ResponseCode":200,"Messages":""},"Data":{"Result":0}}"#.utf8)
        let okDecoded = try JSONDecoder().decode(CameraCurrentSDResponse.self, from: okJSON)
        XCTAssertEqual(okDecoded.header?.responseCode, 200)
        XCTAssertEqual(okDecoded.data?.result, 0)

        let failJSON = Data(#"{"Header":{"ResponseCode":200},"Data":{"Result":-1}}"#.utf8)
        let failDecoded = try JSONDecoder().decode(CameraCurrentSDResponse.self, from: failJSON)
        XCTAssertEqual(failDecoded.data?.result, -1)
    }

    func testGalleryShareAndPreviewFallbackRequests() {
        let rawJPEG = CameraGalleryItem(
            imageID: "IMG_0100",
            fileName: "P1000100.RW2",
            type: CameraMediaType.rawPlusJPEG.rawValue,
            fileSize: 32_000_000,
            rating: nil,
            date: "2026-12-09 10:00:00",
            burstCount: nil,
            burstType: nil,
            burstID: nil,
            thumbnailCategory: nil
        )
        // 默认优先发成片 JPEG，避免 AirDrop 时携带 30MB+ RAW。
        XCTAssertEqual(rawJPEG.shareRequests(preferDisplayableMedia: true).map(\.type), [.jpeg])
        XCTAssertEqual(rawJPEG.shareRequests(preferDisplayableMedia: false).map(\.type), [.raw, .jpeg])
        XCTAssertEqual(rawJPEG.previewDownloadRequest?.type, .jpeg)

        let rawOnly = CameraGalleryItem(
            imageID: "IMG_0101",
            fileName: "P1000101.RW2",
            type: CameraMediaType.raw.rawValue,
            fileSize: 28_000_000,
            rating: nil,
            date: nil,
            burstCount: nil,
            burstType: nil,
            burstID: nil,
            thumbnailCategory: nil
        )
        XCTAssertEqual(rawOnly.shareRequests(preferDisplayableMedia: true).map(\.type), [.raw])
        XCTAssertEqual(rawOnly.previewDownloadRequest?.type, .raw)

        let video = CameraGalleryItem(
            imageID: "IMG_0102",
            fileName: "P1000102.MP4",
            type: CameraMediaType.mp4.rawValue,
            fileSize: 64_000_000,
            rating: nil,
            date: nil,
            burstCount: nil,
            burstType: nil,
            burstID: nil,
            thumbnailCategory: nil
        )
        XCTAssertEqual(video.shareRequests(preferDisplayableMedia: true).map(\.type), [.mp4])
        XCTAssertNil(video.previewDownloadRequest)
    }

    func testGalleryInfoDecodesOriginalFileNameSizeAndRawSize() throws {
        let json = """
        {
          "Header": { "ResponseCode": 200, "Messages": "" },
          "Data": {
            "StartIndex": 0,
            "Limit": 20,
            "DataList": [
              {
                "ImageId": "IMG_9001",
                "OriginalFileName": "P1009001.JPG",
                "Type": 3,
                "Size": 8450000,
                "RawSize": 34200000,
                "Orientation": 6,
                "Rating": 4,
                "Date": "20261210101500"
              }
            ]
          }
        }
        """
        let decoded = try JSONDecoder().decode(CameraGalleryResponse.self, from: Data(json.utf8))
        let item = try XCTUnwrap(decoded.data?.dataList?.first)
        XCTAssertEqual(item.fileName, "P1009001.JPG")
        XCTAssertEqual(item.fileSize, 8_450_000)
        XCTAssertEqual(item.rawSize, 34_200_000)
        XCTAssertEqual(item.orientation, 6)
        XCTAssertEqual(item.selectionKey, "IMG_9001")

        let originalRequests = item.downloadRequests(preferredJPEGSize: .original)
        XCTAssertEqual(item.expectedDownloadSize(for: originalRequests[0]), 34_200_000)
        XCTAssertEqual(item.expectedDownloadSize(for: originalRequests[1]), 8_450_000)

        // 压缩小图（ImageSize=2）不返回 expectedSize，确保不带 Range 请求头。
        let compressedRequests = item.downloadRequests(preferredJPEGSize: .compressed)
        XCTAssertNil(item.expectedDownloadSize(for: compressedRequests[1]))
    }

    func testBurstInfoInheritsParentImageIdAndType() throws {
        let json = """
        {
          "Header": { "ResponseCode": 200, "Messages": "" },
          "Data": {
            "StartIndex": 0,
            "Limit": 50,
            "Type": 3,
            "DataList": [
              {
                "BurstId": "B001",
                "OriginalFileName": "P1000010.JPG",
                "Size": 6200000,
                "RawSize": 31000000,
                "Orientation": 1,
                "Date": "20261210102000"
              },
              {
                "BurstId": "B002",
                "OriginalFileName": "P1000011.JPG",
                "Size": 6100000,
                "RawSize": 30800000,
                "Orientation": 1,
                "Date": "20261210102001"
              }
            ]
          }
        }
        """
        let decoded = try JSONDecoder().decode(CameraBurstInfoResponse.self, from: Data(json.utf8))
        let frames = decoded.resolvedItems(parentImageID: "BURST_100", parentMediaType: CameraMediaType.rawPlusJPEG.rawValue)
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(frames.map(\.imageID), ["BURST_100", "BURST_100"])
        XCTAssertEqual(frames.map(\.type), [3, 3])
        XCTAssertEqual(frames.map(\.selectionKey), ["BURST_100#B001", "BURST_100#B002"])
        XCTAssertEqual(frames[1].fileName, "P1000011.JPG")
        XCTAssertEqual(frames[1].rawSize, 30_800_000)
    }

    func testResolutionAndOrientationProduceUprightAspectRatio() {
        let landscapeRatio = CameraGalleryItem.aspectRatio(fromResolution: "6000x4000", orientation: 1)
        XCTAssertNotNil(landscapeRatio)
        XCTAssertEqual(landscapeRatio ?? 0, 1.5, accuracy: 0.001)

        // Orientation=6（顺时针 90°）应把传感器横向分辨率转为竖屏宽高比（4000 / 6000）。
        let portraitRatio = CameraGalleryItem.aspectRatio(fromResolution: "6000x4000", orientation: 6)
        XCTAssertNotNil(portraitRatio)
        XCTAssertEqual(portraitRatio ?? 0, 2.0 / 3.0, accuracy: 0.001)

        // Orientation=8（顺时针 270°）与 3（180°）同样符合 EXIF 规范。
        let ccwPortraitRatio = CameraGalleryItem.aspectRatio(fromResolution: "6000x4000", orientation: 8)
        XCTAssertEqual(ccwPortraitRatio ?? 0, 2.0 / 3.0, accuracy: 0.001)
        let rotated180Ratio = CameraGalleryItem.aspectRatio(fromResolution: "6000x4000", orientation: 3)
        XCTAssertEqual(rotated180Ratio ?? 0, 1.5, accuracy: 0.001)
    }

    func testTrimLetterboxBarsRemovesSymmetricBlackBarsOnly() throws {
        let width = 160
        let height = 120
        let bytesPerRow = width * 4
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))

        // 1) 上下各有 10px 纯黑边、中间为亮色内容：应精准裁去黑边为 160x100。
        var letterboxPixels = [UInt8](repeating: 0, count: height * bytesPerRow)
        for y in 10..<(height - 10) {
            for x in 0..<width {
                let offset = y * bytesPerRow + x * 4
                letterboxPixels[offset] = 180
                letterboxPixels[offset + 1] = 180
                letterboxPixels[offset + 2] = 180
                letterboxPixels[offset + 3] = 255
            }
        }
        let letterboxCtx = try XCTUnwrap(
            CGContext(
                data: &letterboxPixels,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            )
        )
        let letterboxImage = try XCTUnwrap(letterboxCtx.makeImage())
        let trimmed = CameraThumbnailCropper.trimLetterboxBars(from: letterboxImage)
        XCTAssertEqual(trimmed.width, 160)
        XCTAssertEqual(trimmed.height, 100)

        // 2) 全黑画面（无内侧内容边缘）：不得误裁。
        var darkPixels = [UInt8](repeating: 0, count: height * bytesPerRow)
        for i in stride(from: 3, to: darkPixels.count, by: 4) {
            darkPixels[i] = 255
        }
        let darkCtx = try XCTUnwrap(
            CGContext(
                data: &darkPixels,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            )
        )
        let darkImage = try XCTUnwrap(darkCtx.makeImage())
        let untouched = CameraThumbnailCropper.trimLetterboxBars(from: darkImage)
        XCTAssertEqual(untouched.width, 160)
        XCTAssertEqual(untouched.height, 120)
    }

    func testPhotoMetadataParsesEXIFAndGPSProperties() throws {
        let properties: [CFString: Any] = [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFMake: "Panasonic",
                kCGImagePropertyTIFFModel: "DC-S9"
            ] as [CFString: Any],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2026:11:29 15:41:00",
                kCGImagePropertyExifLensModel: "TTARTISAN 75F2 L",
                kCGImagePropertyExifPixelXDimension: 6000,
                kCGImagePropertyExifPixelYDimension: 4000,
                kCGImagePropertyExifISOSpeedRatings: [320],
                kCGImagePropertyExifFocalLength: 75.0,
                kCGImagePropertyExifExposureBiasValue: 0.0,
                kCGImagePropertyExifFNumber: 2.0,
                kCGImagePropertyExifExposureTime: 0.004
            ] as [CFString: Any],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 32.05812,
                kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 118.84231,
                kCGImagePropertyGPSLongitudeRef: "E",
                kCGImagePropertyGPSAltitude: 45.0,
                kCGImagePropertyGPSAltitudeRef: 0
            ] as [CFString: Any]
        ]

        let meta = CameraPhotoMetadata.parse(fromProperties: properties)
        XCTAssertTrue(meta.hasDetailedEXIF)
        XCTAssertTrue(meta.hasCoordinates)
        XCTAssertEqual(meta.cameraDisplayName, "Panasonic DC-S9")
        XCTAssertEqual(meta.lensModel, "TTARTISAN 75F2 L")
        XCTAssertEqual(meta.pixelWidth, 4000)
        XCTAssertEqual(meta.pixelHeight, 6000)
        XCTAssertEqual(meta.megapixelsText, "24 MP")
        XCTAssertEqual(meta.dimensionsText, "4000 × 6000")
        XCTAssertEqual(meta.exposureBadges, ["ISO 320", "75 mm", "0 ev", "ƒ2", "1/250 s"])
        XCTAssertEqual(meta.latitude ?? 0, 32.05812, accuracy: 0.00001)
        XCTAssertEqual(meta.longitude ?? 0, 118.84231, accuracy: 0.00001)
        XCTAssertEqual(meta.formattedAltitudeText, "海拔 45 m")
        XCTAssertNotNil(meta.captureDate)
    }

    func testPhotoMetadataParsesSouthernWesternGPSAndDateWithMsFallback() throws {
        let properties: [CFString: Any] = [
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifExposureTime: 1.5,
                kCGImagePropertyExifExposureBiasValue: -0.7,
                kCGImagePropertyExifFNumber: 2.8
            ] as [CFString: Any],
            kCGImagePropertyExifAuxDictionary: [
                kCGImagePropertyExifAuxLensModel: "LUMIX S 20-60/F3.5-5.6"
            ] as [CFString: Any],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 33.8688,
                kCGImagePropertyGPSLatitudeRef: "S",
                kCGImagePropertyGPSLongitude: 151.2093,
                kCGImagePropertyGPSLongitudeRef: "W",
                kCGImagePropertyGPSAltitude: 12.0,
                kCGImagePropertyGPSAltitudeRef: 1
            ] as [CFString: Any]
        ]

        let parsed = CameraPhotoMetadata.parse(fromProperties: properties)
        XCTAssertEqual(parsed.lensModel, "LUMIX S 20-60/F3.5-5.6")
        XCTAssertEqual(parsed.shutterSpeedText, "1.5 s")
        XCTAssertEqual(parsed.exposureBiasText, "-0.7 ev")
        XCTAssertEqual(parsed.apertureText, "ƒ2.8")
        XCTAssertEqual(parsed.latitude ?? 0, -33.8688, accuracy: 0.0001)
        XCTAssertEqual(parsed.longitude ?? 0, -151.2093, accuracy: 0.0001)
        XCTAssertEqual(parsed.altitudeMeters ?? 0, -12.0, accuracy: 0.01)

        let item = CameraGalleryItem(
            imageID: "IMG_9999",
            fileName: "P1099061.JPG",
            type: CameraMediaType.jpeg.rawValue,
            fileSize: 12_400_000,
            rating: nil,
            date: nil,
            burstCount: nil,
            burstType: nil,
            burstID: nil,
            thumbnailCategory: nil,
            orientation: 6,
            resolution: "6000x4000",
            dateWithMs: "20261129154100000",
            photoStyle: "REAL TIME LUT",
            realTimeLutName: "SampleLUT"
        )
        let merged = parsed.merged(with: item, fallbackCameraModel: "DC-S9")
        XCTAssertEqual(merged.cameraDisplayName, "Panasonic DC-S9")
        XCTAssertEqual(merged.pixelWidth, 4000)
        XCTAssertEqual(merged.pixelHeight, 6000)
        XCTAssertNotNil(merged.captureDate)
    }
}

private extension Data {
    init(hex: String) {
        let bytes = hex
            .split(whereSeparator: \.isWhitespace)
            .compactMap { UInt8($0, radix: 16) }
        self.init(bytes)
    }
}
