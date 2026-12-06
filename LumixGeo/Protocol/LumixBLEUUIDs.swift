import CoreBluetooth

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

    static let allCharacteristicUUIDs: [CBUUID] = [
        initialInform,
        appUUID,
        appInfo,
        friendlyName,
        actionMode,
        actionModeResult,
        gpsActionNotification,
        gpsActionStartCommand,
        gpsInformation,
        timeInformation,
        timeActionNotification,
        cameraModelName,
        cameraFirmwareVersion,
        cameraSerialNumber
    ]

    static let notifyCharacteristicUUIDs: [CBUUID] = [
        actionModeResult,
        apState,
        autoTransferStartNotify,
        cameraOperateNotification,
        gpsActionNotification,
        imageTransferNotification,
        timeActionNotification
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
}
