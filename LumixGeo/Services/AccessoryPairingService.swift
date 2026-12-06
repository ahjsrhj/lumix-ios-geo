import AccessorySetupKit
import Combine
import CoreBluetooth
import Foundation
import UIKit

struct AccessorySetupAccessory: Identifiable, Equatable {
    let id: UUID
    let displayName: String
    let isAuthorized: Bool
}

enum AccessoryPairingError: LocalizedError {
    case notFound

    var errorDescription: String? {
        switch self {
        case .notFound:
            return "系统配件库中未找到该相机。"
        }
    }
}

@MainActor
final class AccessoryPairingService: ObservableObject {
    @Published private(set) var isActive = false
    @Published private(set) var isPickerVisible = false
    @Published private(set) var accessories: [AccessorySetupAccessory] = []
    @Published private(set) var lastError: String?

    var onAccessoryAdded: ((AccessorySetupAccessory) -> Void)?
    var onAccessoryRemoved: ((UUID?) -> Void)?
    var onAccessoriesChanged: (([AccessorySetupAccessory]) -> Void)?
    var onPickerVisibilityChanged: ((Bool) -> Void)?
    var onError: ((String) -> Void)?
    var onLog: ((String) -> Void)?

    private var session: ASAccessorySession?
    private var hasActivated = false
    private var pendingPickerRequest = false
    private var pendingAddedAccessory: AccessorySetupAccessory?
    private var postDismissWorkItem: DispatchWorkItem?

    private var isConfiguredInInfoPlist: Bool {
        let supports = Bundle.main.object(
            forInfoDictionaryKey: "NSAccessorySetupKitSupports"
        ) as? [String]
        return supports?.contains("Bluetooth") == true
    }

    func activate() {
        guard isConfiguredInInfoPlist else {
            publishError("当前构建未启用系统配件配对，请使用蓝牙扫描连接。")
            return
        }
        guard !hasActivated else {
            return
        }
        hasActivated = true
        let newSession = session ?? ASAccessorySession()
        session = newSession
        newSession.activate(on: DispatchQueue.main) { [weak self] event in
            MainActor.assumeIsolated {
                self?.handleSessionEvent(event: event)
            }
        }
    }

    func showPicker() {
        lastError = nil
        if isActive {
            presentPicker()
        } else {
            pendingPickerRequest = true
            activate()
        }
    }

    func removeAccessory(
        id: UUID,
        completion: @escaping @MainActor @Sendable (Result<Void, Error>) -> Void
    ) {
        guard let session,
              let accessory = session.accessories.first(where: {
            $0.bluetoothIdentifier == id
        }) else {
            completion(.failure(AccessoryPairingError.notFound))
            return
        }

        session.removeAccessory(accessory) { error in
            Task { @MainActor in
                if let error {
                    completion(.failure(error))
                } else {
                    completion(.success(()))
                }
            }
        }
    }

    private func presentPicker() {
        guard !isPickerVisible else {
            return
        }

        let serviceDescriptor = ASDiscoveryDescriptor()
        serviceDescriptor.bluetoothServiceUUID = CBUUID(
            string: LumixBLEUUIDs.advertisingService.uuidString
        )

        let panasonicDescriptor = ASDiscoveryDescriptor()
        panasonicDescriptor.bluetoothCompanyIdentifier =
            ASBluetoothCompanyIdentifier(
                rawValue: LumixBLEConstants.panasonicCompanyIdentifier
            )
        panasonicDescriptor.bluetoothManufacturerDataBlob = Data([0x03])
        panasonicDescriptor.bluetoothManufacturerDataMask = Data([0xFF])

        let image = UIImage(
            systemName: "camera.fill",
            withConfiguration: UIImage.SymbolConfiguration(
                pointSize: 60,
                weight: .regular
            )
        ) ?? UIImage()
        let serviceItem = ASPickerDisplayItem(
            name: "LUMIX 相机",
            productImage: image,
            descriptor: serviceDescriptor
        )
        let panasonicItem = ASPickerDisplayItem(
            name: "LUMIX 相机（松下）",
            productImage: image,
            descriptor: panasonicDescriptor
        )

        guard let session else {
            return
        }
        session.showPicker(for: [serviceItem, panasonicItem]) { [weak self] error in
            guard let error else {
                return
            }
            let message = error.localizedDescription
            Task { @MainActor [weak self] in
                self?.publishError(message)
            }
        }
    }

    private func handleSessionEvent(event: ASAccessoryEvent) {
        switch event.eventType {
        case .activated:
            isActive = true
            onLog?("系统配件会话已激活（已授权 \(session?.accessories.count ?? 0) 个配件）。")
            refreshAccessories()
            if pendingPickerRequest {
                pendingPickerRequest = false
                presentPicker()
            }

        case .accessoryAdded:
            if let accessory = event.accessory.flatMap(mapAccessory) {
                let shortID = String(accessory.id.uuidString.prefix(8))
                onLog?("系统配件卡片选中：\(accessory.displayName)（id=\(shortID), authorized=\(accessory.isAuthorized)）。")
                if isPickerVisible {
                    pendingAddedAccessory = accessory
                } else {
                    onAccessoryAdded?(accessory)
                    refreshAccessories()
                }
            }

        case .accessoryChanged:
            guard pendingAddedAccessory == nil else {
                return
            }
            refreshAccessories()

        case .accessoryRemoved:
            pendingAddedAccessory = nil
            postDismissWorkItem?.cancel()
            postDismissWorkItem = nil
            onAccessoryRemoved?(event.accessory?.bluetoothIdentifier)
            refreshAccessories()

        case .pickerDidPresent:
            postDismissWorkItem?.cancel()
            postDismissWorkItem = nil
            setPickerVisible(true)

        case .pickerDidDismiss:
            setPickerVisible(false)
            let added = pendingAddedAccessory
            pendingAddedAccessory = nil
            onLog?("系统配件卡片已关闭（新增配件=\(added != nil)）。")

            postDismissWorkItem?.cancel()
            let workItem = DispatchWorkItem { [weak self] in
                guard let self else {
                    return
                }
                self.postDismissWorkItem = nil
                if let added {
                    self.onAccessoryAdded?(added)
                }
                self.refreshAccessories()
            }
            postDismissWorkItem = workItem
            DispatchQueue.main.asyncAfter(
                deadline: .now() + (added == nil ? 0 : 0.4),
                execute: workItem
            )

        case .invalidated:
            isActive = false
            hasActivated = false
            pendingAddedAccessory = nil
            postDismissWorkItem?.cancel()
            postDismissWorkItem = nil
            setPickerVisible(false)
            publishError(event.error?.localizedDescription ?? "配件会话已失效。")
            session = nil

        case .pickerSetupFailed:
            publishError(event.error?.localizedDescription ?? "配件配对失败。")

        default:
            break
        }
    }

    private func refreshAccessories() {
        let mapped = (session?.accessories ?? []).compactMap(mapAccessory)
        accessories = mapped
        onAccessoriesChanged?(mapped)
    }

    private func mapAccessory(_ accessory: ASAccessory) -> AccessorySetupAccessory? {
        guard let identifier = accessory.bluetoothIdentifier else {
            return nil
        }
        return AccessorySetupAccessory(
            id: identifier,
            displayName: accessory.displayName,
            isAuthorized: accessory.state == .authorized
        )
    }

    private func setPickerVisible(_ visible: Bool) {
        guard isPickerVisible != visible else {
            return
        }
        isPickerVisible = visible
        onPickerVisibilityChanged?(visible)
    }

    private func publishError(_ message: String) {
        lastError = message
        onError?(message)
    }
}
