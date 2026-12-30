import Combine
import CoreMedia
import MWDATCamera
import MWDATCore
import MWDATDisplay
import MWDATInputs
import UIKit

#if targetEnvironment(simulator)
    import MWDATMockDevice
#endif

/// One selected wearable, one DAT session. Display and camera have independent lifetimes.
/// This controller never turns a reconnect or a registration callback into a capture.
@MainActor
final class GlassesController: ObservableObject {
    @Published private(set) var registered = false
    @Published private(set) var connected = false
    @Published private(set) var status = "Connect with Meta AI"
    @Published private(set) var firmware = "Check version in Meta AI"
    @Published private(set) var streaming = false
    @Published private(set) var firstFrameMS: Int?
    @Published private(set) var displayActive = false
    private(set) var cardsDelivered = 0
    @Published private(set) var registrationFailure: RegistrationError?
    @Published private(set) var mockDisplay: UIView?
    @Published private(set) var battery: Int?
    // A local lifetime marker lets a trial reject comparisons across reconnects.
    private var connection = UUID()
    var batterySample: FieldLog.GlassesBattery? {
        guard registered, connected, let device, device.linkState == .connected,
            let level = device.batteryLevel else { return nil }
        return FieldLog.GlassesBattery(connection: connection, percent: level)
    }
    @Published private(set) var pairingCode: String?
    @Published private(set) var pairingInProgress = false

    enum Interruption {
        case camera(String)
        case connection(String)
    }

    var onFrame: ((CameraFrame) -> Void)?
    var onCameraEvent: ((String) -> Void)?
    var onDisconnect: ((Interruption) -> Void)?
    var onStatus: ((String) -> Void)?

    private var api: (any WearablesInterface)?
    @Published private(set) var waitingToConnect = UserDefaults.standard.bool(forKey: "glassesSetUp")
    private var device: Device?
    private var interruptionReported = false
    private var session: DeviceSession?
    private var releasingUntil: ContinuousClock.Instant?
    private var camera: Camera?
    private var display: Display?
    private var panelReleasingUntil: ContinuousClock.Instant?
    private var registrationTokens = [any AnyListenerToken]()
    private var deviceTokens = [any AnyListenerToken]()
    private var sessionTokens = [any AnyListenerToken]()
    private var captureTokens = [any AnyListenerToken]()
    private var displayToken: (any AnyListenerToken)?
    private var frameTask: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var permissionCheck: Task<Void, Never>?
    private var permissionCheckBegan = 0.0
    private let cameraAccessError = "Glasses camera access unavailable. Check Meta AI or choose iPhone."
    private var pairingUpdates: Task<Void, Never>?
    private var pendingPairing: WiFiAwarePairingHandle?
    private var captureID: UUID?
    private struct LensRequest {
        let id = UUID()
        let card: LensCard
        let thread: ThreadScreen?
        let click: @Sendable (ThreadAction) -> Void
        enum Phase { case sending, overlappingCapture, waiting, retrying }
        var phase: Phase
    }
    @Published private var pendingCard: LensRequest?
    var lensWaiting: Bool { pendingCard?.phase == .waiting }
    var lensInUse: Bool { pendingCard != nil || displayActive }
    private var displaySend: Task<Void, Never>?
    #if targetEnvironment(simulator)
        private var mock: (any MockGlasses)?
        var beforeLensSend: ((String, String) async throws -> Void)?
    #endif

    private func report(_ message: String) {
        guard message != status else { return }
        status = message
        onStatus?(message)
    }

    private func cancel(_ tokens: [any AnyListenerToken]) {
        Task { for token in tokens { await token.cancel() } }
    }

    func configure() {
        guard api == nil else { return }
        waitingToConnect = false
        do {
            do {
                try Wearables.configure()
            } catch WearablesError.alreadyConfigured {
                // DAT is shared across scenes.
            }
            observeWearables()
            #if targetEnvironment(simulator)
                if ProcessInfo.processInfo.arguments.contains("--mock-glasses") {
                    Task { await enableMock() }
                }
            #endif
        } catch {
            report("Meta setup failed. \(error.localizedDescription)")
        }
    }

    private func observeWearables() {
        cancel(registrationTokens)
        let api = Wearables.shared
        self.api = api
        registrationTokens = [
            api.addRegistrationStateListener { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            },
            api.addDevicesListener { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            },
        ]
        pairingUpdates?.cancel()
        if #available(iOS 26.5, *), Bundle.main.object(forInfoDictionaryKey: "WiFiAwareServices") != nil {
            pairingUpdates = Task { [weak self] in
                for await state in api.wiFiAwarePairingUpdates {
                    guard let self, !Task.isCancelled else { return }
                    switch state {
                    case .awaitingConfirmation(let handle):
                        guard self.captureID != nil, self.device?.identifier == handle.deviceIdentifier else {
                            handle.cancel()
                            continue
                        }
                        self.pendingPairing = handle
                        self.pairingCode = handle.pairingCode
                        self.pairingInProgress = false
                    case .finished:
                        self.resetPairing()
                    @unknown default:
                        self.cancelPairing()
                    }
                }
            }
        }
        refresh()
    }

    func confirmPairing() {
        guard let pendingPairing, !pairingInProgress else { return }
        pairingInProgress = true
        pendingPairing.confirm()
    }

    func cancelPairing() {
        if !pairingInProgress { pendingPairing?.cancel() }
        resetPairing()
    }

    private func resetPairing() {
        pendingPairing = nil
        pairingCode = nil
        pairingInProgress = false
        latestFrameAt = ProcessInfo.processInfo.systemUptime
    }

    private func refresh(linkLost: Bool = false) {
        guard let api else { return }
        let wasConnected = connected
        let wasRegistered = registered
        registered = api.registrationState == .registered
        let devices = registered ? api.devices.compactMap { api.deviceForIdentifier($0) } : []
        // Stay bound to the original device even if another pair appears.
        let selection =
            devices.first { $0.identifier == device?.identifier }
            ?? devices.first { $0.supportsDisplay() && $0.linkState == .connected }
            ?? devices.first { $0.supportsDisplay() }
        let changedDevice = device?.identifier != selection?.identifier
        if device !== selection {
            connection = UUID()
            cancel(deviceTokens)
            deviceTokens = []
            device = selection
            if let selection {
                deviceTokens = [
                    selection.addDeviceStateListener { [weak self, weak selection] state in
                        Task { @MainActor in
                            guard let self, let selection, self.device === selection else { return }
                            // Refresh can see a reconnect before this callback runs.
                            if state.linkState != .connected { self.connection = UUID() }
                            self.refresh(linkLost: state.linkState != .connected)
                        }
                    },
                    selection.addCompatibilityListener { [weak self] _ in
                        Task { @MainActor in self?.refresh() }
                    },
                ]
            }
        }
        battery = selection?.batteryLevel
        connected = selection?.linkState == .connected && selection?.compatibility() == .compatible
        if wasConnected && !connected { connection = UUID() }
        let message: String
        if !registered {
            message = api.registrationState == .registering ? "Finish setup in Meta AI" : "Connect with Meta AI"
        } else if selection?.compatibility() == .deviceUpdateRequired {
            message = "Update your glasses in Meta AI"
        } else if selection?.compatibility() == .sdkUpdateRequired {
            message = "A newer Meta SDK is required"
        } else {
            message = connected ? "Ray-Ban Display connected" : "Wear your glasses and check Bluetooth"
        }
        // DAT reports compatibility but does not expose the installed firmware build.
        firmware =
            mockDisplay == nil
            ? (selection?.compatibility().displayString ?? "Check version in Meta AI")
            : "Simulator · no firmware"
        let lostPrevious = wasConnected && (!connected || changedDevice || linkLost)
        if lostPrevious || (session != nil && session?.deviceId != selection?.identifier) {
            disconnected(connected ? "Glasses connection changed. Start again when ready." : message)
            if connected { report(message) }
        } else if wasRegistered != registered || wasConnected != connected || session == nil {
            report(message)
        }
        if connected && (!wasConnected || changedDevice || linkLost) { interruptionReported = false }
    }

    #if DEBUG
        func cameraPermissionGranted() async -> Bool? {
            guard let api, let device, registered, connected, !cameraInUse,
                let permission = try? await api.checkPermissionStatus(.camera),
                registered, connected, self.device === device, !Task.isCancelled
            else { return nil }
            return permission == .granted
        }
    #endif

    func register() async {
        configure()
        registrationFailure = nil
        guard let api else {
            registrationFailure = .configurationInvalid
            return
        }
        guard !registered else {
            refresh()
            return
        }
        do {
            report("Finish setup in Meta AI")
            try await api.startRegistration()
            refresh()
        } catch {
            registrationFailure = error
            report("Registration failed. \(error.localizedDescription)")
        }
    }

    func handleURL(_ url: URL) async {
        guard AppLink.scheme(url) != nil,
            URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .contains(where: { $0.name == "metaWearablesAction" }) == true
        else { return }
        configure()
        do {
            if try await api?.handleUrl(url) == true {
                registrationFailure = nil
                refresh()
                return
            }
        } catch {
            // Never include callback parameters or SDK error text in diagnostics.
        }
        registrationFailure = .unknown
        report("Couldn’t finish Meta setup. Open Meta AI and reconnect.")
    }

    func openFirmwareUpdate() async {
        do { try await api?.openFirmwareUpdate() } catch { report("Open Meta AI to update the glasses firmware.") }
    }

    func openGlassesAppUpdate() async {
        do { try await api?.openDATGlassesAppUpdate() } catch {
            report("Update the developer app on your glasses in Meta AI.")
        }
    }

    private func disconnected(_ reason: String) {
        stopAll()
        report(reason)
        // A selected frame outlives its session. Notify even after releasing
        // the camera, but coalesce session teardown and link loss.
        guard !interruptionReported else { return }
        interruptionReported = true
        onDisconnect?(.connection(reason))
    }

    // Camera authorization and video transport can fail independently of
    // the device link. Keep a working lens session available for voice replies.
    private func cameraFailed(_ reason: String) {
        guard connected, device?.linkState == .connected else {
            disconnected(reason)
            return
        }
        cancelPendingLens()
        // Both the guided check and the viewfinder use this camera.
        onCameraEvent?("Camera interrupted")
        stopCamera()
        report(reason)
        onDisconnect?(.camera(reason))
    }

    private enum Failure: LocalizedError {
        case message(String)
        var errorDescription: String? {
            switch self {
            case .message(let message): return message
            }
        }
    }

    private func sessionReady(whileRequested: () -> Bool) async throws -> DeviceSession {
        let expected = connection
        let current: DeviceSession
        while true {
            try Task.checkCancellation()
            guard expected == connection, whileRequested() else { throw CancellationError() }
            guard let api, let device, connected else { throw Failure.message(status) }
            if let session {
                current = session
                break
            }
            do {
                current = try api.createSession(deviceSelector: SpecificDeviceSelector(device: device.identifier))
            } catch DeviceSessionError.sessionAlreadyExists {
                // DAT can still own a session just after stop() returns. Retry
                // only our own handoff and only for the original camera or card.
                guard let releasingUntil, ContinuousClock.now < releasingUntil else {
                    throw DeviceSessionError.sessionAlreadyExists
                }
                try await Task.sleep(for: .milliseconds(50))
                continue
            }
            releasingUntil = nil
            interruptionReported = false
            session = current
            sessionTokens = [
                current.errorPublisher.listen { [weak self, weak current] error in
                    Task { @MainActor in
                        guard let self, let current, self.session === current else { return }
                        self.disconnected(
                            error == .datAppOnTheGlassesUpdateRequired
                                ? "Update the developer app on your glasses in Meta AI."
                                : error.localizedDescription)
                    }
                },
                current.statePublisher.listen { [weak self, weak current] state in
                    Task { @MainActor in
                        guard let self, let current, self.session === current else { return }
                        if state == .stopped || state == .paused {
                            self.disconnected("Glasses session ended. Start again when ready.")
                        }
                    }
                },
            ]
            do { try current.start() } catch {
                endSession()
                throw error
            }
            break
        }
        // The second capability may join an already-starting session.
        for _ in 0..<200 {
            guard session === current, expected == connection, whileRequested() else { throw CancellationError() }
            if current.state == .started { return current }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure.message("Glasses did not respond. Check the connection and retry.")
    }

    // Only an explicit start can request access. DAT may continue delivering
    // frames after a permission change without reporting a stream error.
    func recheckCameraPermission() async -> Bool {
        guard let id = captureID else { return false }
        let status = try? await api?.checkPermissionStatus(.camera)
        guard id == captureID, !Task.isCancelled else { return false }
        guard status == .granted, registered, connected else {
            cameraFailed(cameraAccessError)
            return false
        }
        return true
    }

    private func pollCameraPermission(_ id: UUID) {
        let now = ProcessInfo.processInfo.systemUptime
        // Keep the frame watchdog independent of a slow or unresponsive SDK.
        guard permissionCheck == nil else {
            if now - permissionCheckBegan >= 2 { cameraFailed(cameraAccessError) }
            return
        }
        permissionCheckBegan = now
        permissionCheck = Task { [weak self] in
            guard let self, self.captureID == id, await self.recheckCameraPermission() else { return }
            self.permissionCheck = nil
        }
    }

    func startCamera() async {
        configure()
        guard captureID == nil else { return }
        // Capture may begin and end while DAT is still sending. Remember
        // that overlap, but never carry a prior retry into a new capture.
        if let pendingCard {
            if pendingCard.phase == .sending {
                self.pendingCard?.phase = .overlappingCapture
            } else {
                clearDisplay()
            }
        }
        let id = UUID()
        interruptionReported = false
        captureID = id
        let began = ProcessInfo.processInfo.systemUptime
        onCameraEvent?("Opening Glasses")
        firstFrameMS = nil
        do {
            guard let api, registered, connected else { throw Failure.message(status) }
            report("Checking glasses camera permission")
            var permission = try await api.checkPermissionStatus(.camera)
            guard id == captureID else { return }
            if permission != .granted {
                report("Allow camera access in Meta AI, then return to the app.")
                permission = try await api.requestPermission(.camera)
            }
            guard id == captureID else { return }
            guard permission == .granted else {
                throw Failure.message("Allow the glasses camera in Meta AI or choose iPhone.")
            }
            report("Connecting glasses camera")
            let current = try await sessionReady { captureID == id }
            guard id == captureID, await recheckCameraPermission(), id == captureID else { return }
            let config = StreamConfiguration(videoCodec: .raw, resolution: .high, frameRate: 15)
            guard let camera = try current.addCamera(config: config) else {
                throw Failure.message("Camera busy. Close other glasses apps and try again.")
            }
            self.camera = camera
            let stream = camera.stream
            // Drop superseded frames rather than queuing stale images behind UI work.
            let (frames, sink) = AsyncStream<(VideoFrame, CMTime)>.makeStream(bufferingPolicy: .bufferingNewest(1))
            captureTokens = [
                stream.videoFramePublisher.listen { frame in
                    // DAT does not map the glasses video clock to the phone clock.
                    // Remember first arrival in the app, before the async stream.
                    let received = CMClock.hostTimeClock.time
                    sink.yield((frame, received))
                },
                stream.statePublisher.listen { [weak self] state in
                    Task { @MainActor in
                        guard let self, id == self.captureID else { return }
                        if state == .paused || (state == .stopped && self.streaming) {
                            self.cameraFailed("Glasses camera paused. Restart capture or choose iPhone.")
                        }
                    }
                },
                stream.errorPublisher.listen { [weak self] error in
                    Task { @MainActor in
                        guard let self, id == self.captureID else { return }
                        let message: String
                        switch error {
                        case .permissionDenied:
                            message = self.cameraAccessError
                        case .deviceNotFound, .deviceNotConnected, .localNetworkPermissionDenied:
                            message = "Check Bluetooth and allow Local Network and the glasses Wi-Fi, or choose iPhone."
                        default: message = error.localizedDescription
                        }
                        self.cameraFailed(message)
                    }
                },
            ]
            frameTask = Task { [weak self] in
                for await (frame, received) in frames {
                    guard let self, id == self.captureID, !Task.isCancelled else { return }
                    guard let pixel = CMSampleBufferGetImageBuffer(frame.sampleBuffer) else { continue }
                    if !self.streaming {
                        let milliseconds = Int((ProcessInfo.processInfo.systemUptime - began) * 1000)
                        self.firstFrameMS = milliseconds
                        self.onCameraEvent?("Glasses first frame · \(milliseconds) ms")
                        self.streaming = true
                        self.report("Glasses camera active")
                    }
                    self.latestFrameAt = ProcessInfo.processInfo.systemUptime
                    self.onFrame?(CameraFrame(pixels: pixel, hostTime: received))
                }
            }
            latestFrameAt = ProcessInfo.processInfo.systemUptime
            watchdog = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard let self, self.captureID == id else { return }
                    if self.pendingPairing != nil && !self.streaming { continue }
                    let elapsed = ProcessInfo.processInfo.systemUptime - self.latestFrameAt
                    if elapsed > (self.streaming ? 4 : 35) {
                        self.cameraFailed("No recent glasses frame. Retry or choose iPhone.")
                        return
                    }
                    self.pollCameraPermission(id)
                }
            }
            stream.start()
        } catch {
            guard id == captureID else { return }
            cameraFailed(error.localizedDescription)
        }
    }

    private var latestFrameAt = 0.0
    var cameraInUse: Bool { captureID != nil }

    func stopCamera() {
        let wasOpen = captureID != nil
        captureID = nil
        if wasOpen { onCameraEvent?("Closed Glasses") }
        cancelPairing()
        watchdog?.cancel()
        watchdog = nil
        permissionCheck?.cancel()
        permissionCheck = nil
        frameTask?.cancel()
        frameTask = nil
        cancel(captureTokens)
        captureTokens = []
        camera?.stop()
        camera = nil
        streaming = false
        if connected { report("Glasses camera off") }
        if let request = pendingCard, request.phase == .waiting {
            // Change ownership before yielding. A restart or newer caption
            // can now cancel even the interval before the retry starts.
            enqueue(request.card, retry: true)
        } else if pendingCard == nil && display == nil {
            endSession()
        }
    }

    private var inputs: Inputs?
    private var bandTask: Task<Void, Never>?
    private var wantsBand = false
    private var browserEnded: (() -> Void)?
    private var handleBand: ((InputEvent) -> Void)?
    private var threadScreen: UUID?
    @Published private(set) var bandActive = false

    func beginBrowsing(band: Bool, ended: @escaping () -> Void) {
        clearDisplay()
        wantsBand = band
        browserEnded = ended
    }

    func endBrowsing() {
        guard browserEnded != nil else { return }
        browserEnded = nil
        clearDisplay()
    }

    private func detachBand() {
        bandTask?.cancel()
        bandTask = nil
        handleBand = nil
        threadScreen = nil
        if inputs != nil { try? session?.removeInputs() }
        inputs = nil
        bandActive = false
        wantsBand = false
    }

    private func attachBand(_ current: DeviceSession) async {
        guard wantsBand, inputs == nil else { return }
        wantsBand = false
        let config = InputsConfiguration(sources: [.neuralBand], consumeBack: true)
        guard let stream = try? current.addInputs(configuration: config) else { return }
        inputs = stream
        for _ in 0..<60 where stream.state != .active {
            guard inputs === stream, !Task.isCancelled else { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard inputs === stream else { return }
        guard stream.state == .active else {
            try? current.removeInputs()
            inputs = nil
            return
        }
        bandActive = true
        bandTask = Task { [weak self] in
            for await event in stream.events {
                guard let self, self.inputs === stream, !Task.isCancelled else { return }
                self.handleBand?(event)
            }
            if let self, self.inputs === stream { self.clearDisplay() }
        }
    }

    func showThread(_ screen: ThreadScreen, tap: @escaping @MainActor (ThreadAction) -> Void) async -> Bool {
        guard connected, browserEnded != nil, captureID == nil else { return false }
        threadScreen = screen.id
        handleBand = nil
        let action: @Sendable (ThreadAction) -> Void = { [weak self] action in
            Task { @MainActor in
                guard self?.threadScreen == screen.id else { return }
                tap(action)
            }
        }
        let count = cardsDelivered
        await enqueue(LensCard(title: screen.title, text: screen.body), thread: screen, click: action).value
        guard threadScreen == screen.id, cardsDelivered > count else { return false }
        handleBand = { event in
            if let command = screen.action(for: event) { tap(command) }
        }
        return true
    }

    #if targetEnvironment(simulator)
    func mockBand(_ action: ThreadAction) {
        guard let input = mock?.services.input else { return }
        switch action {
        case .send: input.navRight(source: .neuralBand)
        case .open, .reply, .review: input.select(source: .neuralBand)
        case .next: input.navDown(source: .neuralBand)
        case .previous: input.navUp(source: .neuralBand)
        case .cancel, .back, .close: input.back(source: .neuralBand)
        }
    }
    #endif

    func show(title: String, text: String) async {
        guard connected, !Task.isCancelled else { return }
        if browserEnded != nil { clearDisplay() }
        await enqueue(LensCard(title: title, text: text)).value
    }

    @discardableResult
    private func enqueue(_ card: LensCard, retry: Bool = false, thread: ThreadScreen? = nil,
                         click: @escaping @Sendable (ThreadAction) -> Void = { _ in }) -> Task<Void, Never> {
        let phase: LensRequest.Phase = retry ? .retrying : (captureID == nil ? .sending : .overlappingCapture)
        let request = LensRequest(card: card, thread: thread, click: click, phase: phase)
        pendingCard = request
        let previous = displaySend
        previous?.cancel()
        let task = Task { [weak self] in
            _ = await previous?.value
            guard let self, self.pendingCard?.id == request.id, !Task.isCancelled else { return }
            await self.sendCard(request)
        }
        displaySend = task
        return task
    }

    private func sendCard(_ request: LensRequest) async {
        let id = request.id
        do {
            let current = try await sessionReady { pendingCard?.id == id }
            guard pendingCard?.id == id else { return }
            if display == nil {
                // DAT may still own the panel just after stop() returns.
                // Wait only for our own teardown, without resending a card.
                let panel: Display
                while true {
                    guard pendingCard?.id == id, session === current else { return }
                    do {
                        panel = try current.addDisplay()
                        panelReleasingUntil = nil
                        break
                    } catch DeviceSessionError.capabilityAlreadyActive {
                        guard let panelReleasingUntil, ContinuousClock.now < panelReleasingUntil else {
                            throw DeviceSessionError.capabilityAlreadyActive
                        }
                        try await Task.sleep(for: .milliseconds(50))
                    }
                }
                display = panel
                displayToken = panel.statePublisher.listen { [weak self, weak panel] state in
                    Task { @MainActor in
                        guard let self, let panel, self.display === panel else { return }
                        self.displayActive = panel.state == .started
                        if state == .stopped, panel.state == .stopped {
                            // Let the sender handle a failed start or send.
                            // Clearing it here would silently lose the retry.
                            self.releasePanel()
                            if self.pendingCard == nil && self.captureID == nil { self.endSession() }
                        }
                    }
                }
                panel.start()
            }
            guard let panel = display else { throw Failure.message("Lens unavailable.") }
            for _ in 0..<120 where panel.state != .started && display === panel {
                guard pendingCard?.id == id else { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            guard pendingCard?.id == id else { return }
            guard display === panel, panel.state == .started else { throw Failure.message("Lens timed out.") }
            if request.thread != nil {
                await attachBand(current)
                guard pendingCard?.id == id, display === panel else { return }
            }
            let preview = request.card
            let card = FlexBox(direction: .column, spacing: 10) {
                MWDATDisplay.Text(preview.title, style: .heading)
                MWDATDisplay.Text(preview.body, style: .body)
            }.padding(20).background(.card)
            #if targetEnvironment(simulator)
                try await beforeLensSend?(preview.title, preview.body)
            #endif
            guard pendingCard?.id == id else { return }
            if let thread = request.thread {
                try await panel.send(thread.view(band: bandActive, click: request.click))
            } else {
                try await panel.send(card)
            }
            guard pendingCard?.id == id else { return }
            guard display === panel, panel.state == .started else { throw Failure.message("Lens stopped.") }
            pendingCard = nil
            cardsDelivered += 1
        } catch {
            guard pendingCard?.id == id else { return }
            releasePanel()
            if pendingCard?.phase == .overlappingCapture {
                if captureID != nil {
                    pendingCard?.phase = .waiting
                    report("Lens unavailable during capture. Stop the camera to retry.")
                } else {
                    // The camera closed while the first send was in flight.
                    // This attempt starts without capture and cannot loop.
                    enqueue(request.card, retry: true)
                }
            } else {
                pendingCard = nil
                if captureID == nil { endSession() }
                report("Lens unavailable. Read the response on iPhone.")
            }
        }
    }

    func cancelPendingLens() {
        if pendingCard != nil { clearDisplay() }
    }

    private func releasePanel() {
        let ended = browserEnded
        browserEnded = nil
        detachBand()
        defer { ended?() }
        if let displayToken { cancel([displayToken]) }
        displayToken = nil
        if let display {
            panelReleasingUntil = ContinuousClock.now + .seconds(1)
            display.stop()
        }
        display = nil
        displayActive = false
    }

    func clearDisplay() {
        if lensWaiting && connected { report("Lens card dismissed") }
        pendingCard = nil
        displaySend?.cancel()
        displaySend = nil
        releasePanel()
        if captureID == nil { endSession() }
    }

    private func endSession() {
        cancel(sessionTokens)
        sessionTokens = []
        if let session {
            releasingUntil = ContinuousClock.now + .seconds(1)
            session.stop()
        }
        session = nil
    }

    func stopAll() {
        clearDisplay()
        stopCamera()
    }

    func enableMock() async {
        #if targetEnvironment(simulator)
            configure()
            guard api != nil, mock == nil else { return }
            guard let video = Bundle.main.url(forResource: "SimulatedGlasses", withExtension: "mp4") else {
                report("Missing simulated glasses test card.")
                return
            }
            do {
                let kit = MockDeviceKit.shared
                if !kit.isEnabled { kit.enable() }
                let pair = try kit.pairGlasses(model: .metaRayBanDisplay)
                mock = pair
                pair.services.camera.setCameraFeed(fileURL: video)
                mockDisplay = pair.services.display.createPreviewView()
                pair.powerOn()
                pair.unfold()
                pair.don()
                observeWearables()
                for _ in 0..<100 where !connected {
                    do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                }
            } catch {
                report("Simulator glasses setup failed.")
            }
        #endif
    }

    #if targetEnvironment(simulator)
        func mockPermission(granted: Bool) {
            let kit = MockDeviceKit.shared.permissions
            kit.set(.camera, granted ? .granted : .denied)
            kit.setRequestResult(.camera, result: granted ? .granted : .denied)
        }

        func mockBattery(_ percent: Int?) {
            mock?.setBatteryLevel(percent)
        }

        func mockPower(_ on: Bool) {
            if on {
                mock?.powerOn()
                mock?.unfold()
                mock?.don()
            } else {
                mock?.powerOff()
            }
        }

        func removeMock() async {
            stopAll()
            guard api != nil else { return }
            if let mock { await MockDeviceKit.shared.unpairDevice(mock) }
            self.mock = nil
            mockDisplay = nil
            await MockDeviceKit.shared.disable()
            observeWearables()
        }
    #endif
}
