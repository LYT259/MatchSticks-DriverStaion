import Foundation

enum GamepadDeviceCatalog {
    static func merged(hid: [HIDDeviceSnapshot], xinput: [HIDDeviceSnapshot]) -> [HIDDeviceSnapshot] {
        let xinputLocations = Set(xinput.compactMap(\.usbLocationID))
        let filteredHID = hid.filter { device in
            guard let location = device.usbLocationID else { return true }
            return !xinputLocations.contains(location)
        }
        var result: [HIDDeviceSnapshot] = []
        var indices: [String: Int] = [:]
        for var device in filteredHID + xinput {
            let legacyAnonymousID = String(format: "%04x:%04x", device.vendorID, device.productID) + ":\(device.name)"
            // 同款无序列号设备按 USB 位置分槽；同一物理位置的重复接口仍共享身份。
            if device.uniqueID == legacyAnonymousID, let location = device.usbLocationID {
                device.uniqueID += String(format: ":usb:%08x", location)
            }
            if let index = indices[device.uniqueID] {
                let current = result[index]
                let richness = (device.buttonCount, device.axes.count, device.povs.count)
                let currentRichness = (current.buttonCount, current.axes.count, current.povs.count)
                if richness > currentRichness { result[index] = device }
            } else {
                indices[device.uniqueID] = result.count
                result.append(device)
            }
        }
        return result
    }
}

@MainActor
final class GamepadInputManager {
    static let shared = GamepadInputManager()

    var onDevicesChanged: (() -> Void)?
    var onError: ((String) -> Void)? {
        didSet { F310XInputManager.shared.onError = onError }
    }

    func start() {
        HIDInputManager.shared.onDevicesChanged = { [weak self] in
            self?.onDevicesChanged?()
        }
        F310XInputManager.shared.onDevicesChanged = { [weak self] in
            self?.onDevicesChanged?()
        }
        F310XInputManager.shared.onError = onError
        HIDInputManager.shared.start()
        F310XInputManager.shared.start()
    }

    func pollAll() -> [HIDDeviceSnapshot] {
        GamepadDeviceCatalog.merged(
            hid: HIDInputManager.shared.pollAll(),
            xinput: F310XInputManager.shared.pollAll())
    }
}
