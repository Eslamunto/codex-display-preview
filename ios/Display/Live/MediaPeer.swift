import AVFoundation
import Foundation
import WebRTC

/// A single native WebRTC call. The owner handles signaling and microphone permissions.
/// Video is negotiated up front but no outbound video track exists until sharing starts.
@MainActor
final class MediaPeer: NSObject {
    enum MediaFailure: Error { case initialization, closed, gathering, invalidSDP, noVideo }
    private static let factory: RTCPeerConnectionFactory = {
        RTCSetMinDebugLogLevel(.none)
        RTCInitializeSSL()
        return RTCPeerConnectionFactory(
            encoderFactory: RTCDefaultVideoEncoderFactory(),
            decoderFactory: RTCDefaultVideoDecoderFactory()
        )
    }()

    private var connection: RTCPeerConnection?
    private var video: RTCRtpTransceiver?
    private var mic: RTCAudioTrack?
    private var channel: RTCDataChannel?
    private var callbacks: Callbacks?
    private var source: RTCVideoSource?
    private var capturer: RTCVideoCapturer?
    private var lastFrame: UInt64 = 0
    var onMessage: ((Data) -> Void)?
    var onFailure: (() -> Void)?

    #if DEBUG || (targetEnvironment(simulator) && canImport(XCTest))
        // Tests inject native callbacks without changing the network.
        var testDelegateSources: (RTCPeerConnection, RTCDataChannel)? {
            guard let connection, let channel else { return nil }
            return (connection, channel)
        }
    #endif

    func offer(channelLabel: String) async throws -> String {
        guard connection == nil else { throw MediaFailure.initialization }
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let configuration = RTCConfiguration()
        configuration.sdpSemantics = .unifiedPlan
        let factory = Self.factory
        let callbacks = Callbacks(self)
        guard
            let peer = factory.peerConnection(
                with: configuration, constraints: constraints, delegate: callbacks
            )
        else { throw MediaFailure.initialization }
        connection = peer
        self.callbacks = callbacks
        let audio = factory.audioTrack(withTrackId: "mic")
        audio.isEnabled = false
        mic = audio
        let sendOnly = RTCRtpTransceiverInit()
        sendOnly.direction = .sendOnly
        guard peer.add(audio, streamIds: ["input"]) != nil,
            let video = peer.addTransceiver(of: .video, init: sendOnly),
            let data = peer.dataChannel(
                forLabel: channelLabel, configuration: RTCDataChannelConfiguration()
            )
        else { throw MediaFailure.initialization }
        self.video = video
        channel = data
        data.delegate = callbacks
        let offer = try await peer.offer(for: constraints)
        guard peer === connection else { throw MediaFailure.closed }
        try await peer.setLocalDescription(offer)
        // Non-trickle ICE. Send the complete SDP once, including gathered candidates.
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while peer.iceGatheringState != .complete {
            guard peer === connection else { throw MediaFailure.closed }
            guard ContinuousClock.now < deadline else { throw MediaFailure.gathering }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard peer === connection, let sdp = peer.localDescription?.sdp,
            sdp.contains("m=audio "), sdp.contains("m=video "),
            sdp.localizedCaseInsensitiveContains("H264/90000")
        else { throw MediaFailure.invalidSDP }
        return sdp
    }

    func accept(_ answer: String) async throws {
        guard let connection else { throw MediaFailure.closed }
        try await connection.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: answer))
    }

    func setMicrophone(_ enabled: Bool) {
        mic?.isEnabled = enabled
    }

    func setCamera(_ enabled: Bool) throws {
        guard enabled else {
            video?.sender.track?.isEnabled = false
            video?.sender.track = nil
            source = nil
            capturer = nil
            lastFrame = 0
            return
        }
        guard source == nil else { return }
        var direction = RTCRtpTransceiverDirection.inactive
        guard let video, video.currentDirection(&direction), direction == .sendOnly
        else { throw MediaFailure.noVideo }
        let source = Self.factory.videoSource()
        let track = Self.factory.videoTrack(with: source, trackId: UUID().uuidString)
        self.source = source
        capturer = RTCVideoCapturer(delegate: source)
        video.sender.track = track
    }

    @discardableResult
    func sendFrame(_ buffer: CVPixelBuffer) -> Bool {
        guard let source, let capturer else { return false }
        let timestamp = DispatchTime.now().uptimeNanoseconds
        guard timestamp - lastFrame >= 100_000_000 else { return false }
        lastFrame = timestamp
        let frame = RTCVideoFrame(
            buffer: RTCCVPixelBuffer(pixelBuffer: buffer), rotation: ._0,
            timeStampNs: Int64(timestamp)
        )
        source.capturer(capturer, didCapture: frame)
        return true
    }

    /// RTP payload only. ICE addresses, fingerprints, and other peer details
    /// are never passed to diagnostic consumers.
    func sampleTraffic(_ report: @escaping (Int) -> Void) {
        // Late final samples belong to the original call, even after close.
        guard let callbacks else { return }
        // Keep the trial's report closure on its original actor. WebRTC only
        // receives a sendable entry point for the filtered byte counters.
        let deliver: @MainActor @Sendable ([String: Int]) -> Void = { snapshot in
            var increment = 0
            for (id, count) in snapshot {
                let previous = callbacks.byteCounts[id, default: 0]
                if count > previous {
                    callbacks.byteCounts[id] = count
                    increment += count - previous
                }
            }
            if !snapshot.isEmpty { report(increment) }
        }
        connection?.statistics { statistics in
            var snapshot: [String: Int] = [:]
            for (id, stream) in statistics.statistics {
                let key: String
                switch stream.type {
                case "inbound-rtp": key = "bytesReceived"
                case "outbound-rtp": key = "bytesSent"
                default: continue
                }
                snapshot[id] = (stream.values[key] as? NSNumber)?.intValue
            }
            DispatchQueue.main.async { [snapshot] in deliver(snapshot) }
        }
    }

    @discardableResult
    func send(_ message: Data) -> Bool {
        guard let channel, channel.readyState == .open else { return false }
        return channel.sendData(RTCDataBuffer(data: message, isBinary: false))
    }

    func close() {
        callbacks = nil
        onMessage = nil
        onFailure = nil
        mic?.isEnabled = false
        mic = nil
        try? setCamera(false)
        video = nil
        channel?.delegate = nil
        channel?.close()
        channel = nil
        connection?.delegate = nil
        connection?.close()
        connection = nil
    }

    // One delegate per offer. A late callback must match both the original
    // registration and the native sender, even if a native address is reused.
    @MainActor
    fileprivate final class Callbacks: NSObject {
        private weak var owner: MediaPeer?
        private var failed = false
        var byteCounts: [String: Int] = [:]

        init(_ owner: MediaPeer) {
            self.owner = owner
        }

        fileprivate enum Event: Sendable {
            case message(Data)
            case lost
        }

        // Copy only the event and sender identity across queues. The main queue
        // keeps a final receipt ahead of a subsequent loss and Stop's fallback.
        fileprivate nonisolated func enqueue(_ event: Event, from source: AnyObject) {
            let sender = ObjectIdentifier(source)
            DispatchQueue.main.async { [weak self] in
                guard let self, let owner = self.owner, owner.callbacks === self, !self.failed else { return }
                let fromChannel = owner.channel.map(ObjectIdentifier.init) == sender
                switch event {
                case .message(let data):
                    guard fromChannel else { return }
                    owner.onMessage?(data)
                case .lost:
                    guard fromChannel || owner.connection.map(ObjectIdentifier.init) == sender else { return }
                    self.failed = true
                    owner.onFailure?()
                }
            }
        }
    }
}

extension MediaPeer.Callbacks: RTCDataChannelDelegate {
    nonisolated func dataChannelDidChangeState(_ channel: RTCDataChannel) {
        if channel.readyState == .closed { enqueue(.lost, from: channel) }
    }

    nonisolated func dataChannel(_ channel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        enqueue(.message(buffer.data), from: channel)
    }
}

extension MediaPeer.Callbacks: RTCPeerConnectionDelegate {
    nonisolated func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCIceConnectionState) {
        guard state == .failed || state == .disconnected || state == .closed else { return }
        enqueue(.lost, from: peer)
    }
    nonisolated func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCPeerConnectionState) {
        guard state == .failed || state == .disconnected || state == .closed else { return }
        enqueue(.lost, from: peer)
    }
    nonisolated func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCSignalingState) {}
    nonisolated func peerConnection(_ peer: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    nonisolated func peerConnection(_ peer: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    nonisolated func peerConnectionShouldNegotiate(_ peer: RTCPeerConnection) {}
    nonisolated func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCIceGatheringState) {}
    nonisolated func peerConnection(_ peer: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    nonisolated func peerConnection(_ peer: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    nonisolated func peerConnection(_ peer: RTCPeerConnection, didOpen channel: RTCDataChannel) {}
}
