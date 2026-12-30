import UIKit

/// Two percentages can describe battery drain only if the phone stayed on
/// battery power. A brief charging interval invalidates this trial alone.
@MainActor
final class TrialBattery {
    private let notifications: NotificationCenter
    private let power: () -> UIDevice.BatteryState
    private let level: () -> Float
    private let start: Int?
    private var observer: NSObjectProtocol?
    private var externalPower = false
    private var unknownPower = false

    init(notifications: NotificationCenter, power: @escaping () -> UIDevice.BatteryState, level: @escaping () -> Float) {
        self.notifications = notifications
        self.power = power
        self.level = level
        start = Self.percent(level())
        samplePower()
        observer = notifications.addObserver(
            forName: UIDevice.batteryStateDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.samplePower() }
        }
    }

    deinit {
        if let observer { notifications.removeObserver(observer) }
    }

    private static func percent(_ level: Float) -> Int? {
        guard level.isFinite, (0...1).contains(level) else { return nil }
        return Int((level * 100).rounded())
    }

    private func samplePower() {
        switch power() {
        case .unplugged: break
        case .charging, .full: externalPower = true
        case .unknown: unknownPower = true
        @unknown default: unknownPower = true
        }
    }

    func finish() -> String {
        if let observer { notifications.removeObserver(observer) }
        observer = nil
        samplePower()
        if externalPower { return "Unavailable (external power)" }
        if unknownPower { return "Unavailable (power unknown)" }
        guard let start, let end = Self.percent(level()) else { return "Unavailable" }
        return "\(start)% → \(end)%"
    }
}
