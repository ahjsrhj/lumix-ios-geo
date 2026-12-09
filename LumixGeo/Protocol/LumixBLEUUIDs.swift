import CoreBluetooth
import UIKit

enum LumixBLEUUIDs {
    /// BLE 广播过滤服务 UUID（见 LUMIX Lab H5/j.java:342），用于扫描与后台广播过滤匹配。
    static let advertisingService = CBUUID(string: "054AC620-3214-11E6-AC0D-0002A5D5C51B")
    /// 连接后的真正 GATT 主服务 UUID（见 LUMIX Lab H5/d.java:929），包含握手、GPS 与时间等全部特征。
    static let gattService = CBUUID(string: "1FE71B85-8344-4E6A-BF1A-AC7ACDB3F8AF")
    /// 兼容旧命名，等同于 `advertisingService`。
    static let primaryService = advertisingService

    static let initialInform = CBUUID(string: "239C7203-922F-43E9-BDF1-6D1FEDF6F43F")
    static let appUUID = CBUUID(string: "BFF12E7F-5944-4EB6-A90F-48D8786157EA")
    static let appInfo = CBUUID(string: "ED8B1352-5AA7-4155-B7C9-521292DD1932")
    static let friendlyName = CBUUID(string: "05A797B6-9C2F-4D18-99A7-FA61A3880BFE")
    static let actionMode = CBUUID(string: "7644371C-1DDC-4B16-832F-F07C322E311B")
    static let actionModeResult = CBUUID(string: "6C875728-7636-425E-818A-F1D93A39E075")
    static let apState = CBUUID(string: "DCBA3A74-80BC-4919-8EF4-0C9F99CC20DD")
    static let autoTransferStartNotify = CBUUID(string: "52F8C131-DD62-4E34-9283-3086DB261FAD")
    static let sdCardRemovedNotify = CBUUID(string: "CA1B02CB-0CDD-42FB-ABA4-A4212E019FFB")
    static let cameraOperateNotification = CBUUID(string: "16726C35-52EF-4D00-868D-099549A90D9B")
    static let imageTransferNotification = CBUUID(string: "0B29969B-A89A-4636-8E63-575D416663D6")
    static let currentSSID = CBUUID(string: "AD390B65-5607-4C01-9A9F-73E9006F9635")

    static let gpsActionNotification = CBUUID(string: "437E6512-321A-4A94-9281-FAB1BFF49A91")
    static let gpsActionStartCommand = CBUUID(string: "C289B6A4-B9EE-49AB-AB06-7099BB5EDAA8")
    static let gpsInformation = CBUUID(string: "565B4253-8BAC-46AE-8C5D-EC6F94FC8714")

    static let timeInformation = CBUUID(string: "39A02C41-C6E3-4B73-A3EA-537F23F0085A")
    static let timeActionNotification = CBUUID(string: "289270D6-C07D-46DE-BF70-70F5120234D1")

    static let cameraModelName = CBUUID(string: "C623F9BD-BEAE-443B-B5E6-AF4652B81343")
    static let cameraFirmwareVersion = CBUUID(string: "D2A2A363-16A4-43DF-89F4-7817BE9F0CDE")
    static let cameraSerialNumber = CBUUID(string: "F665A6CB-AAC8-4C58-9601-3534A72F47C1")

    // MARK: - 遥控快门

    /// 武装/快门/录像控制单字节指令（Write / WNR）。
    static let shutterActionCommand = CBUUID(string: "BD2014D1-BE15-4FAB-9F47-4D10437F3A89")
    /// 武装结果 ACK（Notify，`0x00` 成功）。
    static let shutterActionResult = CBUUID(string: "21BD7079-2F9A-40AC-91FD-89871A4AC364")

    // MARK: - 镜头信息

    static let lensName = CBUUID(string: "E416BFBD-2716-4976-BE32-1BC28C5B6192")
    static let lensFirmwareVersion = CBUUID(string: "799B5D87-E680-4DDF-BFD7-7B075830AFF3")
    static let lensSerialNumber = CBUUID(string: "D4684037-9580-47E1-98C5-F9D766197E1C")

    // MARK: - 存储卡

    /// 卡槽状态字符串（如 `"SD1,1,SD2,0"`）。
    static let sdCardSlotsInfo = CBUUID(string: "D6BBD828-EB91-4B00-ACFC-B2C5821FF0F7")

    // MARK: - Wi-Fi 频段与地区

    static let readWiFiFrequencyBand = CBUUID(string: "419010C2-3A85-47D6-9E71-A1EA58CED881")
    static let setWiFiFrequencyBand = CBUUID(string: "E1E91DDE-AD9B-4887-9CEE-07A8284BDC16")
    static let cameraDestination = CBUUID(string: "E08508EA-B4F8-4A22-8025-B1F22748E8E4")

    // MARK: - Wi-Fi 凭证与 TLS 指纹

    /// 明文相机热点 SSID。
    static let wifiSSID = CBUUID(string: "657EDBA2-5BC8-42DD-974F-21871D7DBCD1")
    /// XOR 加密密码（需 4 字节会话 key 解密）。
    static let wifiPassword = CBUUID(string: "42D509F7-F122-4816-92D1-5E402D9453CB")
    /// 相机自签证书 SHA-256 十六进制指纹。
    static let certificateFingerprint = CBUUID(string: "1BE8A9E3-178B-46C4-B6B3-43D4A5311FC1")

    static let allCharacteristicUUIDs: [CBUUID] = [
        initialInform,
        appUUID,
        appInfo,
        friendlyName,
        actionMode,
        actionModeResult,
        apState,
        sdCardRemovedNotify,
        gpsActionNotification,
        gpsActionStartCommand,
        gpsInformation,
        timeInformation,
        timeActionNotification,
        cameraModelName,
        cameraFirmwareVersion,
        cameraSerialNumber,
        shutterActionCommand,
        shutterActionResult,
        lensName,
        lensFirmwareVersion,
        lensSerialNumber,
        sdCardSlotsInfo,
        readWiFiFrequencyBand,
        setWiFiFrequencyBand,
        cameraDestination,
        wifiSSID,
        wifiPassword,
        certificateFingerprint,
        currentSSID
    ]

    static let notifyCharacteristicUUIDs: [CBUUID] = [
        actionModeResult,
        apState,
        autoTransferStartNotify,
        sdCardRemovedNotify,
        cameraOperateNotification,
        gpsActionNotification,
        imageTransferNotification,
        timeActionNotification,
        shutterActionResult
    ]

    static func displayName(for uuid: CBUUID) -> String {
        switch uuid {
        case actionModeResult:
            return "ACTION_MODE_RESULT"
        case apState:
            return "AP_STATE"
        case autoTransferStartNotify:
            return "AUTO_TRANSFER_START_NOTIFY"
        case sdCardRemovedNotify:
            return "SD_CARD_REMOVED_NOTIFY"
        case cameraOperateNotification:
            return "CAMERA_OPERATE_NOTIFICATION"
        case gpsActionNotification:
            return "GPS_ACTION_NOTIFICATION"
        case imageTransferNotification:
            return "IMAGE_TRANSFER_NOTIFICATION"
        case timeActionNotification:
            return "TIME_ACTION_NOTIFICATION"
        case shutterActionCommand:
            return "SHUTTER_ACTION_COMMAND"
        case shutterActionResult:
            return "SHUTTER_ACTION_RESULT"
        case lensName:
            return "LENS_NAME"
        case lensFirmwareVersion:
            return "LENS_FM_VERSION"
        case lensSerialNumber:
            return "LENS_SERIAL_NUMBER"
        case sdCardSlotsInfo:
            return "SD_CARD_SLOTS_INFO"
        case readWiFiFrequencyBand:
            return "READ_WIFI_FREQUENCY_BAND"
        case setWiFiFrequencyBand:
            return "SET_WIFI_FREQUENCY_BAND"
        case cameraDestination:
            return "CAMERA_DESTINATION"
        case wifiSSID:
            return "WIFI_SSID"
        case wifiPassword:
            return "WIFI_PASSWORD"
        case certificateFingerprint:
            return "CER_FINGER_PRINT"
        case currentSSID:
            return "CURRENT_SSID"
        default:
            return uuid.uuidString
        }
    }
}

enum LumixBLEConstants {
    static let restoreIdentifier = "com.ahjsrhj.lumixgeo.central"
    static let panasonicCompanyIdentifier: UInt16 = 0x003A
    static let appInfoVersion = "3.1.0"
    static let appInfoText = "LUMIX LUT Creators APP \(appInfoVersion)"

    /// 相机侧登记的 App 身份名（`FRIENDLY_NAME` 特征与 `/auth` 的 `FriendlyName` 必须同值）。
    ///
    /// LUMIX Lab 3.1.0 用 `android.os.Build.MODEL`（`util/M.java:82`），
    /// 相机在 BLE 握手时把它写进 `FRIENDLY_NAME`，`/auth` 再回传同一个值做一致性校验。
    /// 两者不一致时相机会以 `err_critical` 拒绝鉴权。
    @MainActor
    static let clientFriendlyName: String = {
        let model = UIDevice.current.model.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.isEmpty ? "Lumix Geo" : model
    }()
}
