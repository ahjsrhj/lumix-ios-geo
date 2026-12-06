import Combine
import CoreLocation
import Foundation

enum CameraPairingMethod: String, Codable, Equatable {
    case accessorySetupKit
    case coreBluetooth

    var displayName: String {
        switch self {
        case .accessorySetupKit:
            return "系统配件"
        case .coreBluetooth:
            return "蓝牙直连"
        }
    }
}

struct PairedCamera: Codable, Equatable {
    let id: UUID
    var name: String
    var model: String?
    var serialNumber: String?
    var firmwareVersion: String?
    var addressToken: String?
    let pairedAt: Date
    var pairingMethod: CameraPairingMethod

    init(
        id: UUID,
        name: String,
        model: String?,
        serialNumber: String?,
        firmwareVersion: String?,
        addressToken: String? = nil,
        pairedAt: Date,
        pairingMethod: CameraPairingMethod = .coreBluetooth
    ) {
        self.id = id
        self.name = name
        self.model = model
        self.serialNumber = serialNumber
        self.firmwareVersion = firmwareVersion
        self.addressToken = addressToken
        self.pairedAt = pairedAt
        self.pairingMethod = pairingMethod
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case model
        case serialNumber
        case firmwareVersion
        case addressToken
        case pairedAt
        case pairingMethod
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        model = try container.decodeIfPresent(String.self, forKey: .model)
        serialNumber = try container.decodeIfPresent(String.self, forKey: .serialNumber)
        firmwareVersion = try container.decodeIfPresent(
            String.self,
            forKey: .firmwareVersion
        )
        addressToken = try container.decodeIfPresent(String.self, forKey: .addressToken)
        pairedAt = try container.decode(Date.self, forKey: .pairedAt)
        pairingMethod = try container.decodeIfPresent(
            CameraPairingMethod.self,
            forKey: .pairingMethod
        ) ?? .coreBluetooth
    }
}

struct CachedLocation: Codable, Equatable {
    let latitude: Double
    let longitude: Double
    let altitude: Double
    let horizontalAccuracy: Double
    let timestamp: Date

    init(location: CLLocation) {
        latitude = location.coordinate.latitude
        longitude = location.coordinate.longitude
        altitude = location.altitude
        horizontalAccuracy = location.horizontalAccuracy
        timestamp = location.timestamp
    }

    init(
        latitude: Double,
        longitude: Double,
        altitude: Double,
        horizontalAccuracy: Double,
        timestamp: Date
    ) {
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.horizontalAccuracy = horizontalAccuracy
        self.timestamp = timestamp
    }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    func isUsable(maxAge: TimeInterval, maxAccuracy: CLLocationAccuracy) -> Bool {
        guard latitude.isFinite,
              longitude.isFinite,
              altitude.isFinite,
              (-90.0...90.0).contains(latitude),
              (-180.0...180.0).contains(longitude) else {
            return false
        }
        guard horizontalAccuracy >= 0, horizontalAccuracy <= maxAccuracy else {
            return false
        }
        return Date().timeIntervalSince(timestamp) <= maxAge
    }
}

enum LocationPowerMode: String, Codable, CaseIterable, Identifiable {
    case highAccuracy
    case balanced

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .highAccuracy:
            return "高精度"
        case .balanced:
            return "均衡"
        }
    }

    var detail: String {
        switch self {
        case .highAccuracy:
            return "Best 精度，约 5 米更新间隔，优先保证照片定位质量。"
        case .balanced:
            return "十米级精度，约 15 米更新间隔，更省电。"
        }
    }

    var desiredAccuracy: CLLocationAccuracy {
        switch self {
        case .highAccuracy:
            return kCLLocationAccuracyBest
        case .balanced:
            return kCLLocationAccuracyNearestTenMeters
        }
    }

    var distanceFilter: CLLocationDistance {
        switch self {
        case .highAccuracy:
            return 5
        case .balanced:
            return 15
        }
    }
}

@MainActor
final class CameraStore: ObservableObject {
    @Published private(set) var camera: PairedCamera?
    @Published private(set) var syncEnabled: Bool
    @Published private(set) var powerMode: LocationPowerMode
    @Published private(set) var autoTimeSyncEnabled: Bool
    @Published private(set) var notificationsEnabled: Bool
    @Published private(set) var autoYieldOnWiFiEnabled: Bool
    @Published private(set) var cachedLocation: CachedLocation?
    @Published private(set) var yieldResumeDate: Date?

    let clientUUID: UUID

    private let defaults: UserDefaults
    private var lastCachePersistDate = Date.distantPast
    private let cachePersistInterval: TimeInterval = 30

    private enum Keys {
        static let camera = "lumixgeo.camera"
        static let clientUUID = "lumixgeo.clientUUID"
        static let syncEnabled = "lumixgeo.syncEnabled"
        static let powerMode = "lumixgeo.powerMode"
        static let autoTimeSyncEnabled = "lumixgeo.autoTimeSyncEnabled"
        static let notificationsEnabled = "lumixgeo.notificationsEnabled"
        static let autoYieldOnWiFiEnabled = "lumixgeo.autoYieldOnWiFiEnabled"
        static let cachedLocation = "lumixgeo.cachedLocation"
        static let yieldResumeDate = "lumixgeo.yieldResumeDate"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        clientUUID = Self.loadOrCreateClientUUID(defaults: defaults)
        camera = Self.decode(PairedCamera.self, key: Keys.camera, defaults: defaults)
        syncEnabled = defaults.object(forKey: Keys.syncEnabled) as? Bool ?? true
        powerMode = LocationPowerMode(
            rawValue: defaults.string(forKey: Keys.powerMode) ?? ""
        ) ?? .highAccuracy
        autoTimeSyncEnabled =
            defaults.object(forKey: Keys.autoTimeSyncEnabled) as? Bool ?? false
        notificationsEnabled =
            defaults.object(forKey: Keys.notificationsEnabled) as? Bool ?? false
        autoYieldOnWiFiEnabled =
            defaults.object(forKey: Keys.autoYieldOnWiFiEnabled) as? Bool ?? true
        cachedLocation = Self.decode(
            CachedLocation.self,
            key: Keys.cachedLocation,
            defaults: defaults
        )
        if let storedYield = defaults.object(forKey: Keys.yieldResumeDate) as? Date,
           storedYield > Date() {
            yieldResumeDate = storedYield
        } else {
            yieldResumeDate = nil
            defaults.removeObject(forKey: Keys.yieldResumeDate)
        }
    }

    func bindCamera(
        id: UUID,
        name: String,
        addressToken: String? = nil,
        pairingMethod: CameraPairingMethod = .coreBluetooth
    ) {
        if var existing = camera, existing.id == id {
            existing.name = name
            if let addressToken, !addressToken.isEmpty {
                existing.addressToken = addressToken
            }
            existing.pairingMethod = pairingMethod
            camera = existing
        } else {
            camera = PairedCamera(
                id: id,
                name: name,
                model: nil,
                serialNumber: nil,
                firmwareVersion: nil,
                addressToken: addressToken,
                pairedAt: Date(),
                pairingMethod: pairingMethod
            )
        }
        persist(camera, key: Keys.camera)
    }

    func updatePeripheralID(_ newID: UUID, addressToken: String? = nil) {
        guard let existing = camera else {
            return
        }
        let nextToken = addressToken ?? existing.addressToken
        guard existing.id != newID || existing.addressToken != nextToken else {
            return
        }
        camera = PairedCamera(
            id: newID,
            name: existing.name,
            model: existing.model,
            serialNumber: existing.serialNumber,
            firmwareVersion: existing.firmwareVersion,
            addressToken: nextToken,
            pairedAt: existing.pairedAt,
            pairingMethod: existing.pairingMethod
        )
        persist(camera, key: Keys.camera)
    }

    func restoreCamera(_ camera: PairedCamera) {
        self.camera = camera
        persist(camera, key: Keys.camera)
    }

    func updateCameraIdentity(
        model: String?,
        serialNumber: String?,
        firmwareVersion: String?
    ) {
        guard var camera else {
            return
        }

        if let model, !model.isEmpty {
            camera.model = model
        }
        if let serialNumber, !serialNumber.isEmpty {
            camera.serialNumber = serialNumber
        }
        if let firmwareVersion, !firmwareVersion.isEmpty {
            camera.firmwareVersion = firmwareVersion
        }

        self.camera = camera
        persist(camera, key: Keys.camera)
    }

    func clearCamera() {
        camera = nil
        cachedLocation = nil
        yieldResumeDate = nil
        lastCachePersistDate = .distantPast
        defaults.removeObject(forKey: Keys.camera)
        defaults.removeObject(forKey: Keys.cachedLocation)
        defaults.removeObject(forKey: Keys.yieldResumeDate)
    }

    func setYieldResumeDate(_ date: Date?) {
        if let date, date > Date() {
            yieldResumeDate = date
            defaults.set(date, forKey: Keys.yieldResumeDate)
        } else {
            yieldResumeDate = nil
            defaults.removeObject(forKey: Keys.yieldResumeDate)
        }
    }

    func setSyncEnabled(_ enabled: Bool) {
        syncEnabled = enabled
        defaults.set(enabled, forKey: Keys.syncEnabled)
    }

    func setPowerMode(_ mode: LocationPowerMode) {
        powerMode = mode
        defaults.set(mode.rawValue, forKey: Keys.powerMode)
    }

    func setAutoTimeSyncEnabled(_ enabled: Bool) {
        autoTimeSyncEnabled = enabled
        defaults.set(enabled, forKey: Keys.autoTimeSyncEnabled)
    }

    func setNotificationsEnabled(_ enabled: Bool) {
        notificationsEnabled = enabled
        defaults.set(enabled, forKey: Keys.notificationsEnabled)
    }

    func setAutoYieldOnWiFiEnabled(_ enabled: Bool) {
        autoYieldOnWiFiEnabled = enabled
        defaults.set(enabled, forKey: Keys.autoYieldOnWiFiEnabled)
    }

    func saveCachedLocation(_ location: CachedLocation) {
        if let cachedLocation, cachedLocation.timestamp > location.timestamp {
            return
        }
        cachedLocation = location
        let elapsed = Date().timeIntervalSince(lastCachePersistDate)
        guard elapsed >= cachePersistInterval else {
            return
        }
        lastCachePersistDate = Date()
        persist(location, key: Keys.cachedLocation)
    }

    func usableCachedLocation(
        maxAge: TimeInterval = 300,
        maxAccuracy: CLLocationAccuracy = 100
    ) -> CachedLocation? {
        guard let cachedLocation,
              cachedLocation.isUsable(maxAge: maxAge, maxAccuracy: maxAccuracy) else {
            return nil
        }
        return cachedLocation
    }

    private static func loadOrCreateClientUUID(defaults: UserDefaults) -> UUID {
        if let stored = defaults.string(forKey: Keys.clientUUID),
           let uuid = UUID(uuidString: stored) {
            return uuid
        }

        let uuid = UUID()
        defaults.set(uuid.uuidString, forKey: Keys.clientUUID)
        return uuid
    }

    private func persist<T: Encodable>(_ value: T?, key: String) {
        guard let value else {
            defaults.removeObject(forKey: key)
            return
        }

        guard let data = try? JSONEncoder().encode(value) else {
            return
        }
        defaults.set(data, forKey: key)
    }

    private static func decode<T: Decodable>(
        _ type: T.Type,
        key: String,
        defaults: UserDefaults
    ) -> T? {
        guard let data = defaults.data(forKey: key) else {
            return nil
        }
        return try? JSONDecoder().decode(type, from: data)
    }
}
