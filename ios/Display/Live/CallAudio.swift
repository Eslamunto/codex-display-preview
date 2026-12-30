import AVFoundation

@MainActor
protocol CallRouting: AnyObject {
    var onFailure: ((CallAudio.AudioFailure) -> Void)? { get set }
    var privateRoute: Bool { get }
    func requestPermission() async throws
    func prepare(requireHeadset: Bool) async throws
    func checkRequiredRoute() throws
    func begin() throws
    func stop()
}

/// No audio device starts before a user-authorized call. A lost private route
/// terminates the call instead of intentionally falling back to speaker output.
@MainActor
final class CallAudio: CallRouting {
    enum AudioFailure: LocalizedError {
        case permission, route, interruption, configuration

        var errorDescription: String? {
            switch self {
            case .permission: return "Allow microphone access in Settings to start a conversation."
            case .route: return "Connect the glasses or a headset, check the audio route, then try again."
            case .interruption: return "Audio interrupted. Start another call when you’re ready."
            case .configuration: return "Could not start the microphone. Check the audio route and try again."
            }
        }
    }

    private var observers: [NSObjectProtocol] = []
    private enum Phase {
        case idle, authorizing, authorized, preparing, ready, stopped
    }
    private var phase = Phase.idle
    private var inputs = Set<String>()
    private(set) var privateRoute = false
    private var privateOutputs: Set<String>?
    private let device: any LiveAudioDevice
    private let center: NotificationCenter
    private let system: AVAudioSession?
    var onFailure: ((AudioFailure) -> Void)?

    init(device: (any LiveAudioDevice)? = nil, notifications: NotificationCenter = .default) {
        self.device = device ?? SystemLiveAudio()
        self.center = notifications
        self.system = device == nil ? AVAudioSession.sharedInstance() : nil
    }

    // Each call receives its own coordinator. A removal invalidates the
    // attempt even if the original headset is back before permission returns.
    func requestPermission() async throws {
        guard phase == .idle else { throw AudioFailure.configuration }
        phase = .authorizing
        privateOutputs = device.headsetOutputs
        privateRoute = privateOutputs != nil
        observe()
        let granted = await device.requestPermission()
        guard phase == .authorizing else { throw CancellationError() }
        try Task.checkCancellation()
        guard granted else { throw AudioFailure.permission }
        try checkSelection()
        phase = .authorized
    }

    private func checkSelection() throws {
        let current = device.headsetOutputs
        if let privateOutputs, current != privateOutputs { throw AudioFailure.route }
        if let current {
            privateOutputs = current
            privateRoute = true
        }
    }

    func prepare(requireHeadset: Bool) async throws {
        guard phase == .authorized else { throw CancellationError() }
        try checkSelection()
        privateRoute = privateRoute || requireHeadset
        phase = .preparing
        do {
            try await device.prepare(preferHeadset: privateRoute)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as AudioFailure {
            throw error
        } catch {
            throw AudioFailure.configuration
        }
        guard phase == .preparing else { throw CancellationError() }
        try Task.checkCancellation()
        let current = device.headsetOutputs
        guard !privateRoute || current != nil else { throw AudioFailure.route }
        if let privateOutputs, current != privateOutputs, !device.switchedToHandsFree {
            throw AudioFailure.route
        }
        privateOutputs = current
        privateRoute = current != nil
        inputs = device.inputIDs
        guard !inputs.isEmpty else { throw AudioFailure.route }
        phase = .ready
    }

    private func observe() {
        observers.append(
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: system, queue: .main) {
                [weak self] note in
                let removed =
                    (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                    == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
                MainActor.assumeIsolated { self?.routeChanged(removed: removed) }
            })
        observers.append(
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: system, queue: .main) {
                [weak self] note in
                guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                    AVAudioSession.InterruptionType(rawValue: raw) == .began
                else { return }
                MainActor.assumeIsolated { self?.fail(.interruption) }
            })
        observers.append(
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) {
                [weak self] _ in MainActor.assumeIsolated { self?.fail(.configuration) }
            })
    }

    func checkRequiredRoute() throws {
        guard phase == .ready else { throw AudioFailure.configuration }
        let wasPrivate = privateRoute
        try checkSelection()
        let current = device.inputIDs
        guard !current.isEmpty else { throw AudioFailure.route }
        // Joining a headset from phone mode can replace both ports together.
        // Once adopted, neither port may silently move to a different device.
        if !wasPrivate && privateRoute { inputs = current }
        guard current == inputs else { throw AudioFailure.route }
    }

    func begin() throws {
        try checkRequiredRoute()
        device.enabled = true
    }

    private func routeChanged(removed: Bool) {
        guard !removed else { return fail(.route) }
        do {
            switch phase {
            case .authorizing, .authorized: try checkSelection()
            case .ready: try checkRequiredRoute()
            // Activation deliberately changes the Bluetooth profile. Validate
            // its final route before creating any offer or enabling media.
            case .preparing, .idle, .stopped: break
            }
        } catch {
            fail(.route)
        }
    }

    private func fail(_ reason: AudioFailure) {
        guard phase != .stopped else { return }
        let report = onFailure
        stop()
        report?(reason)
    }

    func stop() {
        guard phase != .stopped else { return }
        phase = .stopped
        observers.forEach(center.removeObserver)
        observers.removeAll()
        device.stop()
        privateRoute = false
        privateOutputs = nil
        inputs.removeAll()
    }
}
