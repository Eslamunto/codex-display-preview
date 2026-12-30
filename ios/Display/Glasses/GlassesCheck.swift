#if DEBUG
    import AVFoundation
    import Speech
    import SwiftUI

    /// Opt in from Xcode with --check-glasses. Only fixed events are emitted.
    /// Camera frames are discarded immediately without displaying or saving an image.
    struct GlassesCheck: View {
        @ObservedObject var glasses: GlassesController
        @Environment(\.dismiss) private var dismiss
        @Environment(\.scenePhase) private var phase
        @State private var sent = false
        @State private var confirmed = false
        @State private var attempted = false
        @State private var testing = false
        @State private var decoded = false
        @State private var sending = false
        @State private var busy = false
        @State private var activeCheck: UUID?
        @State private var started = false
        @State private var output: Event?
        @StateObject private var trial = GlassesTrial()
        @State private var askTogether = false
        @State private var cameraAccess: Access = .unknown
        @State private var phoneAccess: Access = .unknown
        @State private var micAccess: Access = .unknown
        @State private var speechAccess: Access = .unknown

        private enum Access: String {
            case granted = "Allowed"
            case denied = "Denied"
            case restricted = "Restricted"
            case unasked = "Not requested"
            case unknown = "Unavailable"
        }

        private enum Event: String {
            case started, setup, registered, connected, disconnected, lensSent, lensUnavailable, lensSeen
            case cameraRequested, frameReceived, cameraStopped, cameraUnavailable, bluetoothOutput, finished
            case unauthorized, invalidConfiguration, missingMetaAI, offline, registrationError
            case rayBanOutput, noBluetoothOutput
        }

        private func emit(_ event: Event) {
            let line = "CodexDisplayCheck " + event.rawValue + "\n"
            if ProcessInfo.processInfo.arguments.contains("--check-glasses") {
                FileHandle.standardOutput.write(Data(line.utf8))
            }
        }

        var body: some View {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        Text("Wear your Ray-Ban Display and keep the iPhone unlocked.")
                            .foregroundStyle(Color.dim)
                        Label(outputLabel, systemImage: "headphones")
                            .font(.callout).accessibilityIdentifier("outputRoute")
                        VStack(alignment: .leading, spacing: 12) {
                            row("Meta AI registration", glasses.registered)
                            row("Compatible glasses connected", glasses.connected)
                            row("Lens accepted test card", sent)
                            row("Card seen by wearer", confirmed)
                            row("Camera frame received", decoded)
                        }.plate()
                        Text(glasses.status).font(.callout).accessibilityIdentifier("checkStatus")
                        if !glasses.registered {
                            Button("Connect with Meta AI") { Task { await connect() } }
                                .buttonStyle(MainButton()).disabled(busy)
                            Text(
                                "If Meta AI says this app can’t connect, verify your developer account and link this phone’s Meta account under Team → Members. Then in Meta AI → Settings → App Info, tap App version five times and enable Developer Mode."
                            ).font(.footnote).foregroundStyle(Color.dim)
                            Link(
                                "Meta’s verification guide",
                                destination: URL(
                                    string: "https://wearables.developer.meta.com/docs/develop/verification/")!)
                        } else if glasses.connected && !trial.running {
                            if sent && !confirmed {
                                Button("I see the test card") {
                                    confirmed = true
                                    emit(.lensSeen)
                                    glasses.clearDisplay()
                                }.buttonStyle(MainButton()).accessibilityIdentifier("confirmLens")
                            }
                            Button(attempted ? "Send test card again" : "Send test card") { Task { await testLens() } }
                                .buttonStyle(MainButton(light: false)).disabled(sending || testing)
                                .accessibilityIdentifier("sendLensCard")
                            if testing {
                                Button("Stop camera") { stopCamera() }
                                    .buttonStyle(MainButton(destructive: true))
                            } else {
                                Button("Test glasses camera") { Task { await testCamera() } }
                                    .buttonStyle(MainButton()).disabled(sending)
                                    .accessibilityIdentifier("testGlassesCamera")
                            }
                        }
                        if !trial.running {
                            Text(
                                "The camera test stops after one frame and leaves the microphone off. If Meta AI asks for permission, allow it and tap the test again."
                            ).font(.footnote).foregroundStyle(Color.dim)
                        }
                        if glasses.connected && !testing {
                            combined
                        }
                        if !testing && !trial.running {
                            DisclosureGroup("Permissions") {
                                VStack(spacing: 12) {
                                    LabeledContent("Glasses camera", value: cameraAccess.rawValue)
                                    LabeledContent("iPhone camera", value: phoneAccess.rawValue)
                                    LabeledContent("Microphone", value: micAccess.rawValue)
                                    LabeledContent("Speech recognition", value: speechAccess.rawValue)
                                    Text("Checking access does not request permission or start recording.")
                                        .font(.footnote).foregroundStyle(Color.dim)
                                }.padding(.top, 12)
                            }.plate().accessibilityIdentifier("permissions")
                        }
                    }.padding(20)
                }
                .navigationTitle("Glasses check")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Done") { dismiss() } }
                .safeAreaInset(edge: .top) {
                    if testing || trial.running, let code = glasses.pairingCode {
                        VStack(spacing: 8) {
                            Text("Wi-Fi Aware pairing code  " + code).font(.headline.monospaced())
                            if !glasses.pairingInProgress {
                                Text("Enter this code when asked to pair your glasses.")
                                HStack(spacing: 24) {
                                    Button("Continue") { glasses.confirmPairing() }
                                    Button("Cancel", role: .cancel) { glasses.cancelPairing() }
                                }
                            }
                        }.padding().frame(maxWidth: .infinity).background(Color.ink)
                    }
                }
                .background(Color.ink)
            }
            .alert("Test camera, lens and audio?", isPresented: $askTogether) {
                Button("Cancel", role: .cancel) {}
                Button("Start test") {
                    guard phase == .active, glasses.connected, !sending, !testing else { return }
                    trial.start(glasses, audio: BluetoothProbe())
                }
            } message: {
                Text(
                    "Select your glasses in Control Center and face a test card. The camera stays on while a lens card appears. Say a few words when prompted. The Bluetooth mic checks sound levels and a short cue plays. Nothing is saved or sent to Live."
                )
            }
            .onChange(of: trial.step) { _, step in
                guard ProcessInfo.processInfo.arguments.contains("--check-glasses") else { return }
                FileHandle.standardOutput.write(Data("CodexDisplayCheck combined\(step.rawValue)\n".utf8))
            }
            .task {
                guard !started else { return }
                started = true
                emit(.started)
                readRoute()
                glasses.configure()
                if glasses.registered { emit(.registered) }
                if glasses.connected { emit(.connected) }
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { _ in
                if phase == .active { readRoute() }
            }
            // Setup may fail when returning from Meta AI, after startRegistration already returned.
            .onReceive(glasses.$registrationFailure.dropFirst()) { failure in
                guard let failure else { return }
                switch failure {
                case .unauthorized: emit(.unauthorized)
                case .configurationInvalid: emit(.invalidConfiguration)
                case .metaAINotInstalled: emit(.missingMetaAI)
                case .networkUnavailable: emit(.offline)
                default: emit(.registrationError)
                }
            }
            .onChange(of: glasses.registered) { _, value in if value { emit(.registered) } }
            .onChange(of: glasses.connected) { _, value in
                if value {
                    emit(.connected)
                } else {
                    emit(.disconnected)
                    reset()
                }
            }
            .task(id: AccessState(active: phase == .active, connected: glasses.connected && glasses.registered,
                                  testing: testing || trial.running)) {
                guard phase == .active, !testing, !trial.running else { return }
                await readAccess()
            }
            .onChange(of: phase) { _, next in
                if next == .background {
                    askTogether = false
                    trial.stop()
                    stopCamera()
                }
                if next == .active { readRoute() }
            }
            .onDisappear {
                reset()
                emit(.finished)
            }
        }

        private struct AccessState: Equatable {
            let active, connected, testing: Bool
        }

        // Query only. Permission requests belong to the action that uses
        // the sensor. Microphone audio uses iOS routing, not DAT capture.
        private func readAccess() async {
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized: phoneAccess = .granted
            case .denied: phoneAccess = .denied
            case .restricted: phoneAccess = .restricted
            case .notDetermined: phoneAccess = .unasked
            @unknown default: phoneAccess = .unknown
            }
            switch AVAudioApplication.shared.recordPermission {
            case .granted: micAccess = .granted
            case .denied: micAccess = .denied
            case .undetermined: micAccess = .unasked
            @unknown default: micAccess = .unknown
            }
            switch SFSpeechRecognizer.authorizationStatus() {
            case .authorized: speechAccess = .granted
            case .denied: speechAccess = .denied
            case .restricted: speechAccess = .restricted
            case .notDetermined: speechAccess = .unasked
            @unknown default: speechAccess = .unknown
            }
            cameraAccess = .unknown
            let permitted = await glasses.cameraPermissionGranted()
            guard !Task.isCancelled, phase == .active else { return }
            if let permitted { cameraAccess = permitted ? .granted : .denied }
            if ProcessInfo.processInfo.arguments.contains("--check-glasses") {
                let flags = [cameraAccess, phoneAccess, micAccess, speechAccess].map(\.rawValue).joined(separator: "|")
                FileHandle.standardOutput.write(Data("CodexDisplayAccess \(flags)\n".utf8))
            }
        }

        @ViewBuilder private var combined: some View {
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                Text("Camera, lens and audio").font(.headline)
                if trial.step != .idle {
                    Text(trial.step.message).font(.callout).accessibilityIdentifier("combinedStatus")
                }
                if trial.running {
                    Button("Stop test") { trial.stop() }
                        .buttonStyle(MainButton(destructive: true)).accessibilityIdentifier("stopTogether")
                } else {
                    if trial.step == .confirm {
                        Button("I saw the card and heard the cue") { trial.confirm() }
                            .buttonStyle(MainButton()).accessibilityIdentifier("confirmTogether")
                    }
                    Button("Test together") { askTogether = true }
                        .buttonStyle(MainButton(light: false)).disabled(sending)
                        .accessibilityIdentifier("checkTogether")
                }
            }
        }

        private var outputLabel: String {
            switch output {
            case .rayBanOutput: return "Bluetooth output · Ray-Ban"
            case .bluetoothOutput: return "Bluetooth output · Check which headset is selected"
            case .noBluetoothOutput: return "No Bluetooth output reported by iOS"
            default: return "Checking audio output…"
            }
        }

        // This reads the route iOS already selected. Never activate audio, change
        // the default route or emit an accessory name or identifier.
        private func readRoute() {
            let routes = AVAudioSession.sharedInstance().currentRoute.outputs.filter {
                [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE].contains($0.portType)
            }
            let branded = routes.contains {
                $0.portName.lowercased().filter { $0.isLetter }.contains("rayban")
            }
            let next: Event = branded ? .rayBanOutput : routes.isEmpty ? .noBluetoothOutput : .bluetoothOutput
            guard next != output else { return }
            output = next
            emit(next)
        }

        private func row(_ name: String, _ passed: Bool) -> some View {
            Label(name, systemImage: passed ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(passed ? Color.sea : Color.dim)
                .accessibilityValue(passed ? "Passed" : "Pending")
        }

        private func connect() async {
            guard !busy else { return }
            busy = true
            emit(.setup)
            UserDefaults.standard.set(true, forKey: "glassesSetUp")
            await glasses.register()
            busy = false
        }

        private func testLens() async {
            guard !sending, !testing, glasses.connected, phase == .active else { return }
            sending = true
            attempted = true
            let previous = glasses.cardsDelivered
            await glasses.show(title: "Codex Display", text: "Your display is connected.")
            sending = false
            guard glasses.connected, !Task.isCancelled else { return }
            sent = glasses.cardsDelivered > previous
            emit(sent ? .lensSent : .lensUnavailable)
        }

        private func testCamera() async {
            guard !testing, !sending, glasses.connected, phase == .active else { return }
            glasses.clearDisplay()
            testing = true
            decoded = false
            let id = UUID()
            activeCheck = id
            emit(.cameraRequested)
            glasses.onFrame = { frame in
                let buffer = frame.pixels
                guard activeCheck == id, phase == .active, CVPixelBufferGetWidth(buffer) > 0,
                    CVPixelBufferGetHeight(buffer) > 0
                else { return }
                decoded = true
                emit(.frameReceived)
                stopCamera()
            }
            await glasses.startCamera()
            // The controller owns the first-frame timeout and pauses it during pairing.
            while activeCheck == id && glasses.cameraInUse {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { break }
            }
            if activeCheck == id {
                emit(.cameraUnavailable)
                stopCamera()
            }
        }

        private func stopCamera() {
            guard testing else { return }
            activeCheck = nil
            testing = false
            glasses.onFrame = nil
            if glasses.cameraInUse { glasses.stopCamera() }
            emit(.cameraStopped)
        }

        private func reset() {
            trial.stop()
            askTogether = false
            stopCamera()
            glasses.clearDisplay()
            attempted = false
            sent = false
            confirmed = false
            decoded = false
        }
    }
#endif
