import CoreLocation

/// Phone orientation, independent of GNSS course. The phone navigation view
/// rotates with the device while the round display keeps following the
/// direction of travel.
@MainActor
final class DeviceHeadingSource: NSObject, CLLocationManagerDelegate {
    var onChange: ((Double?) -> Void)?

    private let manager = CLLocationManager()

    override init() {
        super.init()
        manager.delegate = self
        manager.headingFilter = 2
        manager.headingOrientation = .portrait
    }

    func start() {
        guard CLLocationManager.headingAvailable() else { return }
        manager.startUpdatingHeading()
    }

    func stop() {
        manager.stopUpdatingHeading()
        onChange?(nil)
    }

    func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        let value = newHeading.trueHeading >= 0
            ? newHeading.trueHeading
            : newHeading.magneticHeading
        guard value.isFinite, value >= 0 else { return }
        onChange?(value)
    }
}
