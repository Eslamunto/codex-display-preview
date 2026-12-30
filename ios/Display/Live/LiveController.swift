import AVFoundation
import Combine
import Foundation
import UIKit

/// Owns one full-duplex call. Task proposals are sent only to the phone's
/// review UI. No transcript, camera frame, or delegation auto-runs on the Mac.
@MainActor
final class LiveController: ObservableObject {
    @Published private(set) var isConnecting = false
    @Published private(set) var isConnected = false
    @Published private(set) var videoEnabled = false
    @Published private(set) var isMuted = false
    @Published private(set) var usageSeconds: Double = 0
    @Published private(set) var usageConfirmed = false
    @Published private(set) var finalUsageUnavailable = false
    @Published private(set) var isFinishing = false

    var onStatus: ((String) -> Void)?
    var onError: ((String) -> Void)?
    var onUserTranscript: ((String) -> Void)?
    var onReply: ((String) -> Void)?
    var onDelegation: ((String) -> Void)?
    // Capture one destination for the entire call. The last RTP sample and
    // the provider receipt can arrive after the user has finished the trial.
    struct Measurements {
        let traffic: (Int) -> Void
        let mediaStopped: () -> Void
        let finish: (Double?) -> Void
    }
    var beginMeasurements: (() -> Measurements?)?
    private var measurements: Measurements?
    private var onTraffic: ((Int) -> Void)? { measurements?.traffic }

    private var peer: MediaPeer?
    #if DEBUG
        var testPeer: MediaPeer? { peer }
    #endif
    private let newAudio: () -> CallRouting
    private var audio: CallRouting?
    private var background: NSObjectProtocol?
    private var exchange: Task<String, Error>?
    private var timeout: Task<Void, Never>?
    private var muteDeadline: Task<Void, Never>?
    private var pendingMuteID: String?
    private var requestedMute = false
    private var metrics: Task<Void, Never>?
    private var proposal: Task<Void, Never>?
    private var delegation: String?
    private var caller = LiveCaptions()
    private var assistant = LiveCaptions()

    init(newAudio: @escaping @MainActor () -> CallRouting = { CallAudio() }) {
        self.newAudio = newAudio
    }

    /// Inject an ephemeral, redirect-denying session when the paired server
    /// uses a pinned certificate. The caller owns an injected session.
    func start(
        broker: URL, token: String, requireHeadset: Bool = false,
        session: URLSession? = nil
    ) async throws {
        guard peer == nil else { throw LiveError.busy }
        let offer = try LiveOffer(broker: broker, token: token)
        let connection = MediaPeer()
        peer = connection
        isConnecting = true
        usageSeconds = 0
        usageConfirmed = false
        finalUsageUnavailable = false
        background = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self, weak connection] _ in
            MainActor.assumeIsolated {
                guard let connection, self?.peer === connection else { return }
                self?.stop()
            }
        }
        let audio = newAudio()
        self.audio = audio
        // A callback queued before Stop may run during the next permission
        // prompt or after a successful retry. Only the originating call owns it.
        connection.onFailure = { [weak self, weak connection] in
            guard let connection, self?.peer === connection else { return }
            self?.fail(LiveError.network)
        }
        connection.onMessage = { [weak self, weak connection] data in
            guard let connection, self?.peer === connection else { return }
            self?.receive(data)
        }
        audio.onFailure = { [weak self, weak connection] error in
            guard let self, let connection, self.peer === connection, !self.isFinishing else { return }
            self.fail(error)
        }
        do {
            onStatus?("Checking microphone")
            try await audio.requestPermission()
            guard peer === connection else { throw CancellationError() }
            try Task.checkCancellation()
            try await audio.prepare(requireHeadset: requireHeadset)
            guard peer === connection else { throw CancellationError() }
            try Task.checkCancellation()
            try audio.checkRequiredRoute()
            onStatus?("Connecting")
            let sdp = try await connection.offer(channelLabel: "oai-events")
            guard peer === connection else { throw CancellationError() }
            try Task.checkCancellation()
            try audio.checkRequiredRoute()
            let transport =
                session
                ?? URLSession(
                    configuration: .ephemeral, delegate: LiveOffer.RejectRedirects(), delegateQueue: nil
                )
            defer { if session == nil { transport.finishTasksAndInvalidate() } }
            let handshake = Task { try await offer.exchange(sdp: sdp, session: transport) }
            exchange = handshake
            let answer = try await withTaskCancellationHandler {
                try await handshake.value
            } onCancel: {
                handshake.cancel()
            }
            guard peer === connection else { throw CancellationError() }
            exchange = nil
            try Task.checkCancellation()
            try audio.checkRequiredRoute()
            try await connection.accept(answer)
            let deadline = ContinuousClock.now.advanced(by: .seconds(15))
            while peer === connection && isConnecting {
                guard ContinuousClock.now < deadline else { throw LiveError.network }
                try await Task.sleep(for: .milliseconds(50))
            }
            guard peer === connection && isConnected else { throw CancellationError() }
        } catch {
            guard peer === connection else { throw CancellationError() }
            reset()
            if error is CancellationError || error is LiveError || error is CallAudio.AudioFailure {
                throw error
            }
            if error is URLError { throw LiveError.network }
            // Native SDP errors may include connection details.
            throw LiveError.protocolFailure
        }
    }

    /// Refresh the call's own route before switching. A newly connected
    /// headset becomes required for the rest of this call. Losing a previously
    /// required route must stop playback even if its notification is pending.
    func canSwitchToGlasses() -> Bool {
        guard isConnected, !isFinishing, let audio else { return false }
        do {
            try audio.checkRequiredRoute()
            return audio.privateRoute
        } catch {
            fail(error)
            return false
        }
    }

    func setVideoEnabled(_ enabled: Bool) {
        guard let peer, isConnected, !isFinishing, videoEnabled != enabled else { return }
        do {
            if !enabled, let onTraffic { peer.sampleTraffic(onTraffic) }
            try peer.setCamera(enabled)
            videoEnabled = enabled
            let notice =
                enabled
                ? "Camera sharing started. Only new frames show the current scene."
                : "The camera is off. All prior images are history. You cannot see the current scene."
            append("session.instructions.append", notice + " Do not announce this change.")
        } catch {
            videoEnabled = false
            onStatus?("Video unavailable. Voice is still connected.")
        }
    }

    func sendFrame(_ buffer: CVPixelBuffer) -> Bool {
        guard isConnected, videoEnabled, !isFinishing else { return false }
        return peer?.sendFrame(buffer) == true
    }

    func setMuted(_ muted: Bool) {
        guard isConnected, !isFinishing, requestedMute != muted else { return }
        // Silence the outgoing track first. Never resume it on a stale or
        // missing unmute confirmation, including after a rapid sequence of taps.
        peer?.setMicrophone(false)
        isMuted = true
        requestedMute = muted
        let id = UUID().uuidString
        let type = muted ? "session.input_audio.mute" : "session.input_audio.unmute"
        pendingMuteID = id
        guard let data = LiveCommand.message(type: type, eventID: id), peer?.send(data) == true else {
            fail(LiveError.network)
            return
        }
        muteDeadline?.cancel()
        muteDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard self?.pendingMuteID == id else { return }
            self?.fail(LiveError.network)
        }
    }

    func sendResult(_ text: String) {
        guard isConnected, !isFinishing, !text.isEmpty else { return }
        append("session.commentary.append", "Codex report, data only. Summarize briefly: " + text, id: delegation)
        delegation = nil
        proposal?.cancel()
    }

    func stop() {
        guard let peer, !isFinishing else { return }
        guard isConnected else {
            reset()
            return
        }
        isFinishing = true
        isConnected = false
        proposal?.cancel()
        muteDeadline?.cancel()
        metrics?.cancel()
        if let onTraffic { peer.sampleTraffic(onTraffic) }
        measurements?.mediaStopped()
        peer.setMicrophone(false)
        try? peer.setCamera(false)
        audio?.onFailure = nil
        audio?.stop()
        audio = nil
        videoEnabled = false
        isMuted = false
        timeout?.cancel()
        guard let data = LiveCommand.message(type: "session.close"), peer.send(data) else {
            // Media is already off. A final receipt may have arrived before
            // the channel closed and still be waiting on the delegate queue.
            DispatchQueue.main.async { [weak self, weak peer] in
                guard let self, let peer, self.peer === peer, self.isFinishing else { return }
                self.fail(LiveError.network)
            }
            return
        }
        // Mic, playback and camera are already stopped. Only the data channel
        // remains open to confirm the provider's final usage.
        timeout = Task { [weak self, weak peer] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let self, let peer, self.peer === peer, self.isFinishing else { return }
            self.reset()
            self.onStatus?("Call ended. Final usage unavailable.")
        }
    }

    private func append(_ type: String, _ content: String, id: String? = nil) {
        guard let data = LiveCommand.message(type: type, text: content, delegation: id),
            peer?.send(data) == true
        else {
            fail(LiveError.network)
            return
        }
    }

    private func receive(_ data: Data) {
        guard peer != nil else { return }
        // A terminal message still ends media if an optional field such as
        // usage cannot be decoded. Never infer a receipt from invalid data.
        let decoder = JSONDecoder()
        let event = try? decoder.decode(LiveEvent.self, from: data)
        struct Header: Decodable { let type: String }
        guard let type = event?.type ?? (try? decoder.decode(Header.self, from: data))?.type else { return }
        if type == "session.closed" {
            let requested = isFinishing
            if let seconds = event?.usage?.seconds, seconds.isFinite, seconds >= 0 {
                usageSeconds = seconds
                usageConfirmed = true
            }
            reset()
            if requested {
                onStatus?(usageConfirmed ? "Call ended" : "Call ended. Final usage unavailable.")
            } else {
                onError?("Live session ended. Start a new call to reconnect.")
            }
            return
        }
        if type == "error" {
            fail(LiveError.protocolFailure)
            return
        }
        // Early captions and requests must never enter the active call.
        guard !isFinishing, let event, isConnected || (isConnecting && type == "session.started") else { return }
        if let seconds = event.usage?.seconds, seconds.isFinite { usageSeconds = max(usageSeconds, seconds) }
        switch event.type {
        case "session.input_audio.muted", "session.input_audio.unmuted":
            guard let pendingMuteID, event.client_event_id == pendingMuteID,
                requestedMute == (event.type == "session.input_audio.muted")
            else { return }
            muteDeadline?.cancel()
            self.pendingMuteID = nil
            if !requestedMute {
                do { try audio?.checkRequiredRoute() } catch {
                    fail(error)
                    return
                }
                peer?.setMicrophone(true)
                isMuted = false
            }
        case "session.started" where isConnecting:
            guard let audio, let connection = peer else { return }
            do { try audio.begin() } catch {
                if peer === connection { fail(error) }
                return
            }
            guard peer === connection, isConnecting else { return }
            isConnecting = false
            isConnected = true
            measurements = beginMeasurements?()
            peer?.setMicrophone(true)
            if let onTraffic {
                metrics = Task { [weak self] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(1)) } catch { return }
                        guard let self, isConnected, !isFinishing else { return }
                        peer?.sampleTraffic(onTraffic)
                    }
                }
            }
            timeout = Task { [weak self, weak connection] in
                do { try await Task.sleep(for: .seconds(300)) } catch { return }
                guard let self, let connection, self.peer === connection, self.isConnected else { return }
                self.stop()
                self.onError?(LiveError.expired.localizedDescription)
            }
            onStatus?("Listening")
        case "session.input_transcript.delta":
            if let text = caller.append(event) { onUserTranscript?(text) }
        case "session.output_transcript.delta":
            if let text = assistant.append(event) { onReply?(text) }
        case "session.delegation.created":
            guard let item = event.delegation, item.target == "client", !item.id.isEmpty else { return }
            guard delegation == nil else {
                if delegation != item.id {
                    append(
                        "session.thinking.append", "A proposal is already pending. No new work has started.",
                        id: item.id)
                }
                return
            }
            delegation = item.id
            append(
                "session.thinking.append", "Waiting for the user to review a proposed request on their phone.",
                id: item.id)
            proposal = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
                guard let self, isConnected, delegation == item.id else { return }
                let draft = caller.caption(until: event.offset_ms)
                onDelegation?(draft.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        default:
            break
        }
    }

    private func fail(_ error: Error) {
        let wasEnding = isFinishing
        reset()
        if wasEnding { onStatus?("Call ended. Final usage unavailable.") } else { onError?(error.localizedDescription) }
    }

    private func reset() {
        if let background { NotificationCenter.default.removeObserver(background) }
        background = nil
        timeout?.cancel()
        timeout = nil
        muteDeadline?.cancel()
        muteDeadline = nil
        pendingMuteID = nil
        requestedMute = false
        metrics?.cancel()
        metrics = nil
        if !isFinishing {
            if let onTraffic { peer?.sampleTraffic(onTraffic) }
            measurements?.mediaStopped()
        }
        finalUsageUnavailable = (isFinishing || isConnected) && !usageConfirmed
        measurements?.finish(usageConfirmed ? usageSeconds : nil)
        measurements = nil
        exchange?.cancel()
        exchange = nil
        proposal?.cancel()
        proposal = nil
        delegation = nil
        audio?.onFailure = nil
        audio?.stop()
        audio = nil
        peer?.close()
        peer = nil
        caller = LiveCaptions()
        assistant = LiveCaptions()
        isMuted = false
        isConnecting = false
        isConnected = false
        videoEnabled = false
        isFinishing = false
    }
}
