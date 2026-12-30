import AVFoundation
import Combine
import os

@MainActor
final class Speech: NSObject, ObservableObject {
    @Published private(set) var listening = false
    @Published private(set) var speaking = false
    @Published private(set) var requesting = false
    private let io: any SpeechIO
    private var run = UUID()
    // A headset can disappear and return with the same port ID. Invalidate
    // earlier audio consent on the posting thread, before the main actor runs.
    private nonisolated let routeRevision = OSAllocatedUnfairLock(initialState: UInt64(0))
    private var utterance: AVSpeechUtterance?
    private var remaining: Substring = ""
    private var onPlaybackStart: ((Double) -> Void)?
    private var expectedDestination: Destination?
    private var expectedInputs: Set<String>?
    private var safetyTimer: Task<Void, Never>?
    var onError: ((String) -> Void)?
    var onFinal: (() -> Void)?
    var onWords: ((String) -> Void)?
    var onInterruption: (() -> Void)?
    var onRouteChange: ((_ interrupted: Bool) -> Void)?

    init(io: (any SpeechIO)? = nil, notifications: NotificationCenter? = nil) {
        self.io = io ?? SystemSpeechIO()
        super.init()
        guard io == nil || notifications != nil else { return }
        let system = io == nil ? AVAudioSession.sharedInstance() : nil
        let nc = notifications ?? NotificationCenter.default
        nc.addObserver(
            self, selector: #selector(interruption(_:)), name: AVAudioSession.interruptionNotification, object: system)
        nc.addObserver(
            self, selector: #selector(route(_:)), name: AVAudioSession.routeChangeNotification, object: system)
        nc.addObserver(
            self, selector: #selector(interruption(_:)), name: AVAudioSession.mediaServicesWereResetNotification,
            object: nil)
    }

    @objc nonisolated private func interruption(_ note: Notification) {
        guard
            note.name == AVAudioSession.mediaServicesWereResetNotification
                || (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                    == AVAudioSession.InterruptionType.began.rawValue
        else { return }
        enqueue(.interruption)
    }

    func interrupted() {
        handle(record(.interruption))
    }

    @objc nonisolated private func route(_ note: Notification) {
        // The route can already be back by the time the main actor runs.
        let removed =
            (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
            == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
        enqueue(removed ? .removal : .change)
    }

    func routeChanged(removed: Bool = false) {
        handle(record(removed ? .removal : .change))
    }

    private enum AudioEvent { case change, removal, interruption }

    private nonisolated func record(_ event: AudioEvent) -> (event: AudioEvent, revision: UInt64) {
        routeRevision.withLock { revision in
            if event != .change { revision &+= 1 }
            return (event, revision)
        }
    }

    private nonisolated func enqueue(_ event: AudioEvent) {
        let recorded = record(event)
        Task { @MainActor in handle(recorded) }
    }

    private func handle(_ recorded: (event: AudioEvent, revision: UInt64)) {
        guard recorded.revision == routeRevision.withLock({ $0 }) else { return }
        onRouteChange?(recorded.event != .change)
        // An explicit retry after the event already owns the new route.
        guard requesting || listening || speaking, !sameRoute else { return }
        if recorded.event == .interruption {
            stop()
            onInterruption?()
        } else {
            routeLost()
        }
    }

    /// Keep the port identity in memory. An unknown output is never a phone
    /// speaker, even if neither route has a headset.
    struct Destination: Equatable {
        fileprivate let revision: UInt64
        private let type: AVAudioSession.Port?
        private let id: String?

        fileprivate init(revision: UInt64, outputs: [(AVAudioSession.Port, String)]) {
            self.revision = revision
            let port = outputs.count == 1 ? outputs.first : nil
            type = port?.0
            id = port?.1
        }

        var isPrivate: Bool {
            guard let type, id?.isEmpty == false else { return false }
            return [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .headphones].contains(type)
        }
        var isPhone: Bool {
            id?.isEmpty == false && (type == .builtInSpeaker || type == .builtInReceiver)
        }
    }
    var destination: Destination {
        let revision = routeRevision.withLock { $0 }
        return Destination(revision: revision, outputs: io.outputs)
    }
    var playingPrivately: Bool {
        speaking && expectedDestination?.isPrivate == true && sameRoute
    }
    private var sameRoute: Bool {
        expectedDestination == destination && (expectedInputs == nil || expectedInputs == io.inputIDs)
    }

    private func routeLost() {
        stop()
        onError?("Audio route changed. Check your headset and tap to try again.")
    }

    private func permissionStillCurrent(_ id: UUID) -> Bool {
        guard run == id, !Task.isCancelled else { return false }
        guard sameRoute else {
            routeLost()
            return false
        }
        return true
    }

    private func prepare(headphones: Bool, recording: Bool) throws {
        let requiresPrivate = headphones || expectedDestination?.isPrivate == true
        try io.prepare(privateAudio: requiresPrivate, recording: recording)
        let current = destination
        guard current.revision == expectedDestination?.revision else {
            throw ServiceError("Audio interrupted. Check the selected output and try again.")
        }
        if requiresPrivate && !current.isPrivate {
            throw ServiceError("Connect the glasses or headphones for private audio.")
        }
        // Only dictation may move to a verified hands-free profile. Spoken
        // replies keep the original destination through every utterance.
        guard recording else { return }
        if expectedDestination?.isPrivate == true && current != expectedDestination && !io.switchedToHandsFree {
            throw ServiceError("Headset changed. Check the selected output and try again.")
        }
        expectedDestination = current
        expectedInputs = io.inputIDs
    }

    var interruptionRevision: UInt64 { routeRevision.withLock { $0 } }

    var handsFreeCapture: Bool {
        sameRoute && io.handsFreeInput && io.outputs.map(\.0) == [.bluetoothHFP]
    }

    func dictate(headphones: Bool, requireHandsFree: Bool = false) async {
        let tapped = destination
        stop()
        let id = run
        expectedDestination = tapped
        requesting = true
        defer { if id == run { requesting = false } }
        let microphone = await io.requestMicrophone()
        guard permissionStillCurrent(id) else { return }
        guard microphone else {
            onError?("Enable microphone access in Settings.")
            return
        }
        let authorized = await io.requestSpeech()
        guard permissionStillCurrent(id) else { return }
        guard authorized else {
            onError?("On-device dictation needs Speech Recognition permission. You can type instead.")
            return
        }
        do {
            try prepare(headphones: headphones, recording: true)
            guard sameRoute else { return routeLost() }
            if requireHandsFree && !handsFreeCapture {
                throw ServiceError("Select the glasses as your Bluetooth headset and retry.")
            }
            try io.startDictation { [weak self] words, done, failed in
                guard let self, self.run == id else { return }
                guard self.sameRoute, !requireHandsFree || self.handsFreeCapture else { return self.routeLost() }
                if let words { self.onWords?(words) }
                if done && !failed { self.onFinal?() }
                if done && self.run == id { self.stop() }
                if failed { self.onError?("Dictation stopped. Check your microphone or type a question.") }
            }
            guard run == id else { return }
            guard sameRoute, !requireHandsFree || handsFreeCapture else { return routeLost() }
            listening = true
            safetyTimer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(45))
                if self?.run == id {
                    self?.stop()
                    if requireHandsFree { self?.onError?("Dictation timed out. Try again.") }
                }
            }
        } catch {
            stop()
            onError?(error.localizedDescription)
        }
    }

    func speak(
        _ text: String, headphones: Bool, destination submitted: Destination? = nil,
        onStart: ((Double) -> Void)? = nil
    ) {
        let target = submitted ?? destination
        guard submitted == nil || target == destination else { return }
        stop()
        guard target.isPrivate || (target.isPhone && !headphones) else {
            onError?("Select the glasses or headphones for private audio, then try again.")
            return
        }
        expectedDestination = target
        do {
            guard sameRoute else { return routeLost() }
            try prepare(headphones: headphones, recording: false)
            remaining = text[...]
            if submitted != nil && remaining.prefix(Self.limit).endIndex != remaining.endIndex {
                let cue = ". The rest is on your iPhone."
                let preview = takeChunk(limit: Self.limit - cue.count)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                remaining = (preview + cue)[...]
            }
            speaking = true
            speakNext(onStart: onStart)
        } catch {
            stop()
            onError?(error.localizedDescription)
        }
    }

    private static let limit = 1200

    /// Prefer whole words but keep progressing through long unbroken text.
    /// Substring boundaries preserve complete Swift characters.
    private func takeChunk(limit: Int) -> String {
        let prefix = remaining.prefix(limit)
        var end = prefix.endIndex
        if end != remaining.endIndex, !remaining[end].isWhitespace,
            let space = prefix.lastIndex(where: \.isWhitespace)
        {
            end = remaining.index(after: space)
        }
        let chunk = String(remaining[..<end])
        remaining = remaining[end...]
        return chunk
    }

    private func speakNext(onStart: ((Double) -> Void)? = nil) {
        guard !remaining.isEmpty else { return stop() }
        let line = AVSpeechUtterance(string: takeChunk(limit: Self.limit))
        guard sameRoute else { return routeLost() }
        trackPlayback(line, onStart: onStart)
        io.speak(line, delegate: self)
    }

    func trackPlayback(_ line: AVSpeechUtterance, onStart: ((Double) -> Void)?) {
        utterance = line
        onPlaybackStart = onStart
    }

    func stop() {
        run = UUID()
        safetyTimer?.cancel()
        requesting = false
        utterance = nil
        remaining = ""
        onPlaybackStart = nil
        io.stop()
        expectedDestination = nil
        expectedInputs = nil
        speaking = false
        listening = false
    }
}

extension Speech: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        let began = ProcessInfo.processInfo.systemUptime
        Task { @MainActor in
            guard utterance === self.utterance else { return }
            if self.speaking && !self.sameRoute { return self.routeLost() }
            let callback = self.onPlaybackStart
            self.onPlaybackStart = nil
            callback?(began)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in if utterance === self.utterance { self.speakNext() } }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in if utterance === self.utterance { self.stop() } }
    }
}
