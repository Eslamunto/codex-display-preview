#if DEBUG
    import AVFoundation
    import Combine

    /// The probe never returns a recording or a transcript.
    @MainActor
    protocol TrialHeadset: AnyObject {
        func prepare() async throws
        func listen() async throws
        var active: Bool { get }
        var signal: Bool { get }
        func play()
        var speaking: Bool { get }
        var finished: Bool { get }
        func stop()
    }

    @MainActor
    final class GlassesTrial: ObservableObject {
        enum Step: String, Error {
            case idle, preparing, camera, card, listening, cue, confirm, confirmed
            case simulator, microphone, headset, noCamera, noLens, noSignal, noOverlap, stopped

            var message: String {
                switch self {
                case .idle: return ""
                case .preparing: return "Checking microphone permission…"
                case .camera: return "Starting the glasses camera. Keep looking at the test card."
                case .card: return "Sending a fresh card to the lens…"
                case .listening: return "Say a few words now. Listening for sound for up to six seconds."
                case .cue: return "Listen for the words “Sound check complete.”"
                case .confirm: return "Capture stopped. Did you see “Sound check” and hear the cue through the glasses?"
                case .confirmed:
                    return "You confirmed the lens and sound while the camera and Bluetooth mic were active."
                case .simulator: return "Use a physical iPhone and glasses for the audio test."
                case .microphone: return "Allow microphone access for Codex Display in iPhone Settings, then try again."
                case .headset: return "Check that your glasses are the selected Bluetooth headset and try again."
                case .noCamera: return "Try the single-frame camera test first, then retry this check."
                case .noLens: return "The lens was unavailable during capture. Try the camera and lens separately."
                case .noSignal: return "No clear microphone signal. Try speaking again when prompted."
                case .noOverlap: return "Couldn’t confirm video during playback. Try a single frame, then use the lens."
                case .stopped: return "Test stopped. Tap to start a new check."
                }
            }
        }
        @Published private(set) var step = Step.idle
        private var glasses: GlassesController?
        private var audio: TrialHeadset?
        private var task: Task<Void, Never>?
        private var overlap = false
        var running: Bool { task != nil }

        func start(_ glasses: GlassesController, audio: TrialHeadset) {
            guard !running, !glasses.cameraInUse else { return }
            self.glasses = glasses
            self.audio = audio
            overlap = false
            step = .preparing
            task = Task { [weak self] in
                guard let self, !Task.isCancelled else { return }
                do {
                    try await self.check(glasses, audio)
                    if !Task.isCancelled { self.end(.confirm) }
                } catch {
                    if !Task.isCancelled { self.end(error as? Step ?? .headset) }
                }
            }
        }

        private func check(_ glasses: GlassesController, _ audio: TrialHeadset) async throws {
            try await audio.prepare()
            try Task.checkCancellation()
            guard glasses.connected else { throw Step.noCamera }
            glasses.clearDisplay()
            step = .camera
            glasses.onFrame = { [weak self, weak glasses] _ in
                guard let self, self.step == .cue, let glasses, glasses.displayActive,
                    audio.active, audio.speaking
                else { return }
                // Only this boolean survives the callback. A frame before the cue does not count.
                self.overlap = true
            }
            await glasses.startCamera()
            try Task.checkCancellation()
            while glasses.cameraInUse && !glasses.streaming {
                try await Task.sleep(for: .milliseconds(100))
            }
            guard glasses.streaming else { throw Step.noCamera }
            step = .card
            let cards = glasses.cardsDelivered
            await glasses.show(title: "Sound check", text: "When the phone says to speak, say a few words.")
            try Task.checkCancellation()
            guard glasses.streaming, glasses.cardsDelivered > cards, glasses.displayActive else { throw Step.noLens }
            try await audio.listen()
            try Task.checkCancellation()
            step = .listening
            for _ in 0..<120 {
                try await Task.sleep(for: .milliseconds(50))
                guard glasses.streaming, glasses.displayActive else { throw Step.noOverlap }
                guard audio.active else { throw Step.headset }
                if audio.signal { break }
            }
            guard audio.signal else { throw Step.noSignal }
            step = .cue
            audio.play()
            for _ in 0..<100 {
                try await Task.sleep(for: .milliseconds(50))
                guard glasses.streaming, glasses.displayActive else { throw Step.noOverlap }
                guard audio.active else { throw Step.headset }
                if audio.finished { break }
            }
            guard audio.finished, overlap else { throw Step.noOverlap }
        }

        func confirm() {
            if step == .confirm { step = .confirmed }
        }

        func stop() {
            if running { end(.stopped) }
        }

        private func end(_ result: Step) {
            task?.cancel()
            task = nil
            audio?.stop()
            audio = nil
            // Cancel a deferred lens card before releasing the camera.
            glasses?.onFrame = nil
            glasses?.stopAll()
            glasses = nil
            step = result
        }
    }

    /// Uses only the Bluetooth hands-free route. Buffers never leave the input
    /// tap, which reports the presence of sound before the spoken cue begins.
    @MainActor
    final class BluetoothProbe: NSObject, TrialHeadset, AVSpeechSynthesizerDelegate {
        private let session = AVAudioSession.sharedInstance()
        private let engine = AVAudioEngine()
        private let synth = AVSpeechSynthesizer()
        private var route: [String]?
        private var soundBuffers = 0
        private var installed = false
        private var activated = false
        private var line: AVSpeechUtterance?
        private(set) var finished = false
        private(set) var speaking = false
        var signal: Bool { soundBuffers >= 3 }

        private var current: [String]? {
            let path = session.currentRoute
            guard path.inputs.count == 1, path.outputs.count == 1,
                let mic = path.inputs.first, mic.portType == .bluetoothHFP,
                let ear = path.outputs.first, ear.portType == .bluetoothHFP
            else { return nil }
            return [mic.uid, ear.uid]
        }

        var active: Bool { route != nil && route == current && engine.isRunning }

        func prepare() async throws {
            #if targetEnvironment(simulator)
                throw GlassesTrial.Step.simulator
            #else
                guard hasBluetoothOutput else { throw GlassesTrial.Step.headset }
                guard await AVAudioApplication.requestRecordPermission() else { throw GlassesTrial.Step.microphone }
            #endif
        }

        private var hasBluetoothOutput: Bool {
            let outputs = session.currentRoute.outputs
            return outputs.count == 1
                && outputs.allSatisfy { [.bluetoothHFP, .bluetoothA2DP, .bluetoothLE].contains($0.portType) }
        }

        func listen() async throws {
            guard hasBluetoothOutput else { throw GlassesTrial.Step.headset }
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP])
            try session.setActive(true)
            activated = true
            let inputs = session.availableInputs?.filter { $0.portType == .bluetoothHFP } ?? []
            if current == nil, inputs.count == 1 { try session.setPreferredInput(inputs[0]) }
            for _ in 0..<30 {
                if current != nil { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            try Task.checkCancellation()
            guard let current else { throw GlassesTrial.Step.headset }
            route = current
            let center = NotificationCenter.default
            center.addObserver(
                self, selector: #selector(changed), name: AVAudioSession.routeChangeNotification,
                object: session)
            for name in [AVAudioSession.interruptionNotification, AVAudioSession.mediaServicesWereResetNotification] {
                center.addObserver(self, selector: #selector(interrupted), name: name, object: nil)
            }

            let node = engine.inputNode
            let format = node.outputFormat(forBus: 0)
            guard format.channelCount > 0, format.sampleRate > 0 else { throw GlassesTrial.Step.headset }
            node.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
                var energy: Float = 0
                for i in 0..<Int(buffer.frameLength) {
                    let value = channel[i * buffer.stride]
                    energy += value * value
                }
                if energy / Float(buffer.frameLength) > 0.0001 {
                    Task { @MainActor in
                        guard let self, self.active, self.line == nil else { return }
                        self.soundBuffers += 1
                    }
                }
            }
            installed = true
            engine.prepare()
            try engine.start()
        }

        @objc private nonisolated func changed() {
            Task { @MainActor in if self.route != self.current { self.stop() } }
        }

        @objc private nonisolated func interrupted() {
            Task { @MainActor in self.stop() }
        }

        func play() {
            guard active && signal else { return }
            synth.delegate = self
            synth.usesApplicationAudioSession = true
            let phrase = AVSpeechUtterance(string: "Sound check complete.")
            phrase.voice = AVSpeechSynthesisVoice(language: "en-US")
            line = phrase
            synth.speak(phrase)
        }

        nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
            Task { @MainActor in if self.line === utterance && self.active { self.speaking = true } }
        }

        nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
            Task { @MainActor in
                guard self.line === utterance else { return }
                self.speaking = false
                self.finished = true
            }
        }

        func stop() {
            NotificationCenter.default.removeObserver(self)
            route = nil
            line = nil
            speaking = false
            synth.stopSpeaking(at: .immediate)
            if installed {
                engine.stop()
                engine.inputNode.removeTap(onBus: 0)
                installed = false
            }
            if activated { try? session.setActive(false, options: .notifyOthersOnDeactivation) }
            activated = false
        }
    }
#endif
