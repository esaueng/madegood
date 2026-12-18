import CoreMotion
import Foundation
import WaterKit

/// The iPhone's barometer for voyage log entries (#122): the latest pressure while a leg
/// records. It reads the pressure at the phone, not corrected to sea level; aboard, that
/// is within a few tenths of a hectopascal of it. Unavailable without a barometer or Motion
/// & Fitness access, when entries simply have no reading.
@MainActor
final class VoyageBarometer {
    private let altimeter = CMAltimeter()
    private(set) var isRunning = false
    private(set) var latest: VoyageQuickLog.Barometer?

    func start() {
        guard !isRunning, CMAltimeter.isRelativeAltitudeAvailable() else { return }
        switch CMAltimeter.authorizationStatus() {
        case .denied, .restricted: return
        default: break
        }
        isRunning = true
        altimeter.startRelativeAltitudeUpdates(to: .main) { [weak self] data, _ in
            // Kilopascals.
            guard let kilopascals = data?.pressure.doubleValue else { return }
            let reading = VoyageQuickLog.Barometer(pressure: kilopascals * 1000, time: Date.now.timeIntervalSince1970)
            MainActor.assumeIsolated { self?.latest = reading }
        }
    }

    func stop() {
        guard isRunning else { return }
        altimeter.stopRelativeAltitudeUpdates()
        isRunning = false
    }
}
