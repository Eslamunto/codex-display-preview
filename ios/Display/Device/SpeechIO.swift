import AVFoundation
import Speech

/// The speech coordinator owns user intent. The device adapter owns iOS
/// permissions, the audio session and the lifetime of the engine and synthesizer.
@MainActor
protocol SpeechIO: AnyObject {
    var outputs: [(AVAudioSession.Port, String)] { get }
    var inputIDs: Set<String> { get }
    var handsFreeInput: Bool { get }
    var switchedToHandsFree: Bool { get }
    func requestMicrophone() async -> Bool
    func requestSpeech() async -> Bool
    func prepare(privateAudio: Bool, recording: Bool) throws
    func startDictation(_ receive: @escaping @MainActor (String?, Bool, Bool) -> Void) throws
    func speak(_ line: AVSpeechUtterance, delegate: AVSpeechSynthesizerDelegate)
    func stop()
}

@MainActor
final class SystemSpeechIO: SpeechIO {
    private let engine = AVAudioEngine()
    private let synth = AVSpeechSynthesizer()
    private let system = AVAudioSession.sharedInstance()
    private var installed = false
    private var active = false
    private var recognition: SFSpeechRecognitionTask?
    private(set) var switchedToHandsFree = false

    var outputs: [(AVAudioSession.Port, String)] {
        system.currentRoute.outputs.map { ($0.portType, $0.uid) }
    }
    var inputIDs: Set<String> { Set(system.currentRoute.inputs.map(\.uid)) }

    var handsFreeInput: Bool {
        let inputs = system.currentRoute.inputs
        return inputs.count == 1 && inputs[0].portType == .bluetoothHFP && !inputs[0].uid.isEmpty
    }

    func requestMicrophone() async -> Bool { await AVAudioApplication.requestRecordPermission() }

    func requestSpeech() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
        }
    }

    func prepare(privateAudio: Bool, recording: Bool) throws {
        let before = system.currentRoute.outputs
        // Keep an existing stereo headset in playback mode for spoken answers.
        // Only dictation needs to move it to its hands-free microphone.
        if !recording, before.count == 1, before.first?.portType == .bluetoothA2DP {
            try system.setCategory(.playback, mode: .spokenAudio)
        } else {
            try system.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothHFP])
        }
        try system.setActive(true)
        active = true
        if privateAudio && HeadsetRoute.outputs(system) == nil {
            let inputs = system.availableInputs?.filter { $0.portType == .bluetoothHFP } ?? []
            if inputs.count == 1 { try system.setPreferredInput(inputs[0]) }
        }
        if !privateAudio, system.currentRoute.outputs.map(\.portType) == [.builtInReceiver],
            recording || before.first?.portType == .builtInSpeaker
        {
            try system.overrideOutputAudioPort(.speaker)
        }
        switchedToHandsFree = recording && HeadsetRoute.switchedToHandsFree(from: before, in: system)
    }

    func startDictation(_ receive: @escaping @MainActor (String?, Bool, Bool) -> Void) throws {
        guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable, recognizer.supportsOnDeviceRecognition
        else { throw ServiceError("On-device dictation needs an installed language. You can type instead.") }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            throw ServiceError("The selected microphone isn’t ready.")
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in request.append(buffer) }
        installed = true
        recognition = recognizer.recognitionTask(with: request) { result, error in
            let words = result?.bestTranscription.formattedString
            let failed = error != nil
            let done = result?.isFinal == true || failed
            Task { @MainActor in receive(words, done, failed) }
        }
        engine.prepare()
        try engine.start()
    }

    func speak(_ line: AVSpeechUtterance, delegate: AVSpeechSynthesizerDelegate) {
        line.voice = AVSpeechSynthesisVoice(
            language: Locale.current.identifier.replacingOccurrences(of: "_", with: "-"))
        synth.delegate = delegate
        synth.speak(line)
    }

    func stop() {
        switchedToHandsFree = false
        if installed {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            installed = false
        }
        recognition?.cancel()
        recognition = nil
        if synth.delegate != nil {
            synth.stopSpeaking(at: .immediate)
            synth.delegate = nil
        }
        if active { try? system.setActive(false, options: .notifyOthersOnDeactivation) }
        active = false
    }
}
