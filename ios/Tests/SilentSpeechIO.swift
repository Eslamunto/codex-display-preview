#if DEBUG
    import AVFoundation
    @testable import CodexDisplay

    /// No session, microphone, recognition service or audio renderer.
    @MainActor
    final class SilentSpeechIO: SpeechIO {
        var privateOutputs: Set<String>? = ["A"]
        var otherOutputs: [(AVAudioSession.Port, String)] = [(.builtInSpeaker, "phone")]
        var outputs: [(AVAudioSession.Port, String)] {
            privateOutputs?.map { (.headphones, $0) } ?? otherOutputs
        }
        var inputIDs: Set<String> = ["mic"]
        var handsFreeInput = false
        var switchedToHandsFree = false
        var microphonePermission: () async -> Bool = { true }
        var speechPermission: () async -> Bool = { true }
        var onPrepare: (() -> Void)?
        var receive: (@MainActor (String?, Bool, Bool) -> Void)?
        private(set) var active = false
        private(set) var playbacks = 0
        private(set) var dictations = 0
        private(set) var line: AVSpeechUtterance?
        private(set) var preparations = [Bool]()

        func requestMicrophone() async -> Bool { await microphonePermission() }
        func requestSpeech() async -> Bool { await speechPermission() }
        func prepare(privateAudio: Bool, recording: Bool) throws {
            preparations.append(privateAudio)
            active = true
            onPrepare?()
        }
        func startDictation(_ receive: @escaping @MainActor (String?, Bool, Bool) -> Void) throws {
            dictations += 1
            self.receive = receive
        }
        func speak(_ line: AVSpeechUtterance, delegate: AVSpeechSynthesizerDelegate) {
            playbacks += 1
            self.line = line
        }
        func stop() {
            active = false
            line = nil
            receive = nil
        }
    }
#endif
