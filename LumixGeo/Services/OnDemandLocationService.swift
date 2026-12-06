import Combine
import CoreLocation
import Foundation

@MainActor
final class OnDemandLocationService: NSObject, ObservableObject {
    @Published private(set) var authorizationStatus: CLAuthorizationStatus = .notDetermined
    @Published private(set) var isUpdating = false
    @Published private(set) var lastLocation: CLLocation?
    @Published private(set) var lastError: String?

    var onLocationUpdate: ((CLLocation) -> Void)?
    var onAuthorizationChange: ((CLAuthorizationStatus) -> Void)?
    var onError: ((Error, Bool) -> Void)?
    var isConnectionActive: (() -> Bool)?

    private let manager = CLLocationManager()
    private var oneShotCompletion: ((Result<CLLocation, Error>) -> Void)?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = 5
        manager.pausesLocationUpdatesAutomatically = false
        manager.activityType = .other
        authorizationStatus = manager.authorizationStatus
    }

    func requestAlwaysAuthorization() {
        guard authorizationStatus == .notDetermined ||
                authorizationStatus == .authorizedWhenInUse else {
            return
        }
        manager.requestAlwaysAuthorization()
    }

    @discardableResult
    func start(powerMode: LocationPowerMode) -> Bool {
        guard authorizationStatus == .authorizedAlways else {
            stop()
            lastError = "后台定位需要“始终允许”位置权限。"
            return false
        }

        lastError = nil
        manager.desiredAccuracy = powerMode.desiredAccuracy
        manager.distanceFilter = powerMode.distanceFilter
        manager.pausesLocationUpdatesAutomatically = false
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true

        if !isUpdating {
            manager.startUpdatingLocation()
            isUpdating = true
        }
        return true
    }

    func stop() {
        if let completion = oneShotCompletion {
            oneShotCompletion = nil
            completion(
                .failure(
                    NSError(
                        domain: "LumixGeo.Location",
                        code: 3,
                        userInfo: [
                            NSLocalizedDescriptionKey: "定位请求已取消。"
                        ]
                    )
                )
            )
        }
        manager.stopUpdatingLocation()
        isUpdating = false
    }

    func apply(powerMode: LocationPowerMode) {
        manager.desiredAccuracy = powerMode.desiredAccuracy
        manager.distanceFilter = powerMode.distanceFilter
    }

    func requestOneShotLocation(
        completion: @escaping (Result<CLLocation, Error>) -> Void
    ) {
        guard authorizationStatus == .authorizedAlways ||
                authorizationStatus == .authorizedWhenInUse else {
            completion(
                .failure(
                    NSError(
                        domain: "LumixGeo.Location",
                        code: 1,
                        userInfo: [
                            NSLocalizedDescriptionKey: "尚未授予定位权限。"
                        ]
                    )
                )
            )
            return
        }

        oneShotCompletion = completion
        manager.requestLocation()
    }

    func freshestLocation(
        maxAge: TimeInterval = 300,
        maxAccuracy: CLLocationAccuracy = 100
    ) -> CLLocation? {
        let candidates = [manager.location, lastLocation].compactMap { $0 }
        return candidates
            .filter {
                CLLocationCoordinate2DIsValid($0.coordinate) &&
                    $0.altitude.isFinite &&
                    $0.horizontalAccuracy >= 0 &&
                    $0.horizontalAccuracy <= maxAccuracy &&
                    Date().timeIntervalSince($0.timestamp) <= maxAge
            }
            .max(by: { $0.timestamp < $1.timestamp })
    }
    private func handleDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        authorizationStatus = status
        onAuthorizationChange?(status)

        if status != .authorizedAlways && isUpdating {
            stop()
        }
    }

    private func handleDidUpdateLocations(_ locations: [CLLocation]) {
        guard let location = locations.last,
              location.horizontalAccuracy >= 0 else {
            return
        }

        if let check = isConnectionActive, !check() {
            stop()
            return
        }

        lastLocation = location
        lastError = nil

        if let completion = oneShotCompletion {
            oneShotCompletion = nil
            completion(.success(location))
        }

        if isUpdating {
            onLocationUpdate?(location)
        }
    }

    private func handleDidFailWithError(_ error: Error) {
        if let clError = error as? CLError, clError.code == .locationUnknown {
            return
        }

        lastError = error.localizedDescription

        if let completion = oneShotCompletion {
            oneShotCompletion = nil
            completion(.failure(error))
        }

        let isFatal: Bool
        if let clError = error as? CLError {
            isFatal = clError.code == .denied
        } else {
            isFatal = false
        }

        onError?(error, isFatal)

        if isFatal && isUpdating {
            stop()
        }
    }
}

extension OnDemandLocationService: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated {
            handleDidChangeAuthorization(manager)
        }
    }

    nonisolated func locationManager(
        _ manager: CLLocationManager,
        didUpdateLocations locations: [CLLocation]
    ) {
        MainActor.assumeIsolated {
            handleDidUpdateLocations(locations)
        }
    }

    nonisolated func locationManager(
        _ manager: CLLocationManager,
        didFailWithError error: Error
    ) {
        MainActor.assumeIsolated {
            handleDidFailWithError(error)
        }
    }
}
