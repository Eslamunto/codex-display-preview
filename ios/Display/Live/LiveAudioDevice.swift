import AVFoundation
import WebRTC

/// Dictation and calls use the same private output policy. Never persist port details.
enum HeadsetRoute {
    static func readyForVoice(
        expectingHandsFree: Bool, inputs: [AVAudioSession.Port], outputs: [AVAudioSession.Port]
    ) -> Bool {
        if expectingHandsFree || inputs.contains(.bluetoothHFP) || outputs.contains(.bluetoothHFP) {
            return inputs == [.bluetoothHFP] && outputs == [.bluetoothHFP]
        }
        return !inputs.isEmpty && !outputs.isEmpty
    }

    static func outputs(_ session: AVAudioSession) -> Set<String>? {
        let outputs = session.currentRoute.outputs
        guard !outputs.isEmpty,
            outputs.allSatisfy({ [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .headphones].contains($0.portType) })
        else { return nil }
        return Set(outputs.map(\.uid))
    }

    static func switchedToHandsFree(from before: [AVAudioSessionPortDescription], in session: AVAudioSession) -> Bool {
        let after = session.currentRoute.outputs
        return before.count == 1 && after.count == 1
            && before.first?.portType == .bluetoothA2DP && after.first?.portType == .bluetoothHFP
            && before.first?.portName == after.first?.portName
            && session.availableInputs?.filter({ $0.portType == .bluetoothHFP }).count == 1
    }
}

@MainActor
protocol LiveAudioDevice: AnyObject {
    var headsetOutputs: Set<String>? { get }
    var inputIDs: Set<String> { get }
    var switchedToHandsFree: Bool { get }
    var enabled: Bool { get set }
    func requestPermission() async -> Bool
    func prepare(preferHeadset: Bool) async throws
    func stop()
}

@MainActor
final class SystemLiveAudio: LiveAudioDevice {
    private let audio = RTCAudioSession.sharedInstance()
    private let system = AVAudioSession.sharedInstance()
    private var originalConfiguration: RTCAudioSessionConfiguration?
    private var active = false
    private(set) var switchedToHandsFree = false

    var headsetOutputs: Set<String>? { HeadsetRoute.outputs(system) }
    var inputIDs: Set<String> { Set(system.currentRoute.inputs.map(\.uid)) }
    var enabled: Bool {
        get { audio.isAudioEnabled }
        set { audio.isAudioEnabled = newValue }
    }

    func requestPermission() async -> Bool { await AVAudioApplication.requestRecordPermission() }

    func prepare(preferHeadset: Bool) async throws {
        let before = system.currentRoute.outputs
        try activate(preferHeadset: preferHeadset)
        // The headset speaker can switch first. Keep WebRTC disabled until
        // both hands-free ports are ready instead of pinning the phone mic.
        let needsHandsFree = before.contains { [.bluetoothA2DP, .bluetoothHFP].contains($0.portType) }
        let deadline = ContinuousClock.now + .milliseconds(1500)
        while true {
            guard active else { throw CancellationError() }
            let route = system.currentRoute
            let ready = HeadsetRoute.readyForVoice(
                expectingHandsFree: needsHandsFree, inputs: route.inputs.map(\.portType),
                outputs: route.outputs.map(\.portType))
            if ready && (!preferHeadset || headsetOutputs != nil) { break }
            guard ContinuousClock.now < deadline else { throw CallAudio.AudioFailure.route }
            try await Task.sleep(for: .milliseconds(50))
        }
        switchedToHandsFree = HeadsetRoute.switchedToHandsFree(from: before, in: system)
    }

    private func activate(preferHeadset: Bool) throws {
        audio.useManualAudio = true
        audio.isAudioEnabled = false
        originalConfiguration = RTCAudioSessionConfiguration.webRTC()
        let settings = RTCAudioSessionConfiguration()
        settings.mode = AVAudioSession.Mode.voiceChat.rawValue
        settings.category = AVAudioSession.Category.playAndRecord.rawValue
        settings.categoryOptions = [.allowBluetoothHFP]
        RTCAudioSessionConfiguration.setWebRTC(settings)
        audio.lockForConfiguration()
        defer { audio.unlockForConfiguration() }
        try audio.setCategory(.playAndRecord, mode: .voiceChat, options: settings.categoryOptions)
        try audio.setActive(true)
        active = true
        if preferHeadset, headsetOutputs == nil {
            let hfp = system.availableInputs?.filter { $0.portType == .bluetoothHFP } ?? []
            if hfp.count == 1 { try audio.setPreferredInput(hfp[0]) }
        }
    }

    func stop() {
        guard let originalConfiguration else { return }
        self.originalConfiguration = nil
        audio.isAudioEnabled = false
        RTCAudioSessionConfiguration.setWebRTC(originalConfiguration)
        switchedToHandsFree = false
        if active {
            active = false
            audio.lockForConfiguration()
            try? audio.setActive(false)
            audio.unlockForConfiguration()
        }
    }
}
