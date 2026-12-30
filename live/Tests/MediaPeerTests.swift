import AVFoundation
import XCTest
import WebRTC

/// Loopback exercise with two native peer connections and zero physical input.
final class MediaPeerTests: XCTestCase {
    // Use the actual delegate senders with hardware audio disabled.
    @MainActor
    private func open(_ caller: MediaPeer) async throws -> (RTCPeerConnection, RTCDataChannel) {
        let audio = RTCAudioSession.sharedInstance()
        audio.useManualAudio = true
        audio.isAudioEnabled = false
        _ = try await caller.offer(channelLabel: "test-events")
        return try XCTUnwrap(caller.testDelegateSources)
    }

    private func drainCallbacks() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @MainActor
    func testRetiredDelegateCannotDeliverWhenSenderIdentityIsReused() async throws {
        let caller = MediaPeer()
        defer { caller.close() }
        let (_, oldChannel) = try await open(caller)
        let retired = try XCTUnwrap(oldChannel.delegate)
        caller.close()
        let (_, current) = try await open(caller)
        let active = try XCTUnwrap(current.delegate)
        var messages: [Data] = []
        caller.onMessage = { messages.append($0) }
        // Model a late callback with a sender identity that matches the new
        // channel. The retired delegate must still belong to its original call.
        retired.dataChannel(current, didReceiveMessageWith: RTCDataBuffer(data: Data([1]), isBinary: false))
        active.dataChannel(current, didReceiveMessageWith: RTCDataBuffer(data: Data([2]), isBinary: false))
        await drainCallbacks()
        XCTAssertEqual(messages, [Data([2])])
    }

    @MainActor
    func testCloseDropsPendingMessagesAndLossBeforeCallbacksDrain() async throws {
        let caller = MediaPeer()
        let (connection, channel) = try await open(caller)
        let receiver = try XCTUnwrap(channel.delegate)
        let transport = try XCTUnwrap(connection.delegate)
        receiver.dataChannel(channel, didReceiveMessageWith: RTCDataBuffer(data: Data([1]), isBinary: false))
        transport.peerConnection(connection, didChange: RTCIceConnectionState.failed)
        caller.close()
        caller.onMessage = { _ in XCTFail("A closed session delivered a message.") }
        caller.onFailure = { XCTFail("A closed session reported a failure.") }
        await drainCallbacks()
    }

    @MainActor
    func testOrderedMessageBurstEndsAtFirstTransportLoss() async throws {
        let caller = MediaPeer()
        defer { caller.close() }
        let (connection, channel) = try await open(caller)
        let receiver = try XCTUnwrap(channel.delegate)
        let transport = try XCTUnwrap(connection.delegate)
        var events: [UInt8] = []
        caller.onMessage = { events.append(contentsOf: $0) }
        caller.onFailure = { events.append(64) }
        for byte in UInt8(0)..<64 {
            receiver.dataChannel(channel, didReceiveMessageWith: RTCDataBuffer(data: Data([byte]), isBinary: false))
        }
        transport.peerConnection(connection, didChange: RTCIceConnectionState.disconnected)
        transport.peerConnection?(connection, didChange: RTCPeerConnectionState.failed)
        receiver.dataChannel(channel, didReceiveMessageWith: RTCDataBuffer(data: Data([65]), isBinary: false))
        await drainCallbacks()
        XCTAssertEqual(events, Array(UInt8(0)...64))
    }

    @MainActor
    func testCombinedTransportLossUsesNativeWebRTCSelector() async throws {
        let caller = MediaPeer()
        defer { caller.close() }
        for terminal in [RTCPeerConnectionState.failed, .disconnected, .closed] {
            let (connection, _) = try await open(caller)
            let delegate = try XCTUnwrap(connection.delegate)
            XCTAssertTrue(delegate.responds(to: NSSelectorFromString("peerConnection:didChangeConnectionState:")))
            var failures = 0
            caller.onFailure = { failures += 1 }
            for state in [RTCPeerConnectionState.new, .connecting, .connected] {
                delegate.peerConnection?(connection, didChange: state)
            }
            await drainCallbacks()
            XCTAssertEqual(failures, 0)
            delegate.peerConnection?(connection, didChange: terminal)
            await drainCallbacks()
            XCTAssertEqual(failures, 1, "Transport state \(terminal.rawValue)")
            caller.close()
        }
    }

    @MainActor
    func testICEClosurePreservesPriorReceiptAndReportsFailureOnce() async throws {
        let caller = MediaPeer()
        defer { caller.close() }
        let (connection, channel) = try await open(caller)
        let receiver = try XCTUnwrap(channel.delegate)
        let transport = try XCTUnwrap(connection.delegate)
        var events: [String] = []
        caller.onMessage = { events.append(String(decoding: $0, as: UTF8.self)) }
        caller.onFailure = { events.append("lost") }
        let receipt = RTCDataBuffer(data: Data("receipt".utf8), isBinary: false)
        receiver.dataChannel(channel, didReceiveMessageWith: receipt)
        transport.peerConnection(connection, didChange: RTCIceConnectionState.closed)
        await drainCallbacks()
        XCTAssertEqual(events, ["receipt", "lost"])
        transport.peerConnection(connection, didChange: RTCIceConnectionState.disconnected)
        transport.peerConnection(connection, didChange: RTCIceConnectionState.failed)
        receiver.dataChannel(channel, didReceiveMessageWith: receipt)
        await drainCallbacks()
        XCTAssertEqual(events, ["receipt", "lost"])
    }

    @MainActor
    func testRetiredTransportCannotInterruptOrMessageRetry() async throws {
        let caller = MediaPeer()
        defer { caller.close() }
        let (retired, oldChannel) = try await open(caller)
        let oldReceiver = try XCTUnwrap(oldChannel.delegate)
        let oldTransport = try XCTUnwrap(retired.delegate)
        caller.close()
        let (current, channel) = try await open(caller)
        let receiver = try XCTUnwrap(channel.delegate)
        let transport = try XCTUnwrap(current.delegate)
        var events: [String] = []
        caller.onMessage = { events.append(String(decoding: $0, as: UTF8.self)) }
        caller.onFailure = { events.append("lost") }
        let late = RTCDataBuffer(data: Data("old".utf8), isBinary: false)
        oldTransport.peerConnection(retired, didChange: RTCIceConnectionState.failed)
        oldTransport.peerConnection?(retired, didChange: RTCPeerConnectionState.disconnected)
        oldReceiver.dataChannel(oldChannel, didReceiveMessageWith: late)
        oldReceiver.dataChannelDidChangeState(oldChannel)
        // The active delegate also rejects an unrelated native sender.
        transport.peerConnection(retired, didChange: RTCIceConnectionState.failed)
        receiver.dataChannel(oldChannel, didReceiveMessageWith: late)
        receiver.dataChannel(channel, didReceiveMessageWith: RTCDataBuffer(data: Data("new".utf8), isBinary: false))
        await drainCallbacks()
        XCTAssertEqual(events, ["new"])
        transport.peerConnection(current, didChange: RTCIceConnectionState.failed)
        await drainCallbacks()
        XCTAssertEqual(events, ["new", "lost"])
    }

    @MainActor
    func testCameraToggleAndDataChannel() async throws {
        let audio = RTCAudioSession.sharedInstance()
        audio.useManualAudio = true
        audio.isAudioEnabled = false
        let caller = MediaPeer()
        defer { caller.close() }
        let offer = try await caller.offer(channelLabel: "test-events")
        XCTAssertTrue(offer.contains("m=audio "))
        XCTAssertTrue(offer.contains("m=video "))
        XCTAssertTrue(offer.contains("a=sendonly"))
        XCTAssertTrue(offer.contains("H264/90000"))
        XCTAssertTrue(offer.contains("a=candidate:"))
        XCTAssertThrowsError(try caller.setCamera(true))

        let factory = RTCPeerConnectionFactory(
            encoderFactory: RTCDefaultVideoEncoderFactory(), decoderFactory: RTCDefaultVideoDecoderFactory()
        )
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let remote = Loopback()
        let peer = try XCTUnwrap(factory.peerConnection(with: config, constraints: constraints, delegate: remote))
        defer { peer.close() }
        try await peer.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: offer))
        let answer = try await peer.answer(for: constraints)
        try await peer.setLocalDescription(answer)
        for _ in 0..<200 where peer.iceGatheringState != .complete {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(peer.iceGatheringState, .complete)
        let text = try XCTUnwrap(peer.localDescription?.sdp)
        let received = expectation(description: "data channel message")
        var gotMessage = false
        caller.onMessage = { data in
            XCTAssertEqual(data, Data("echo".utf8))
            if !gotMessage { gotMessage = true; received.fulfill() }
        }
        try await caller.accept(text)
        for _ in 0..<100 {
            if caller.send(Data("echo".utf8)) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        await fulfillment(of: [received], timeout: 5)
        let stream = try XCTUnwrap(peer.transceivers.first(where: { $0.mediaType == .video }))
        let track = try XCTUnwrap(stream.receiver.track as? RTCVideoTrack)
        let target = Sink()
        track.add(target)
        defer { track.remove(target) }
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
        let image = try XCTUnwrap(buffer)
        // Solid synthetic input. No microphone or camera hardware is used.
        CVPixelBufferLockBaseAddress(image, [])
        memset(CVPixelBufferGetBaseAddress(image), 0x99, CVPixelBufferGetBytesPerRow(image) * 240)
        CVPixelBufferUnlockBaseAddress(image, [])
        caller.sendFrame(image)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(target.frames, 0)
        for _ in 1...2 {
            let before = target.frames
            try caller.setCamera(true)
            for _ in 0..<25 {
                caller.sendFrame(image)
                try await Task.sleep(for: .milliseconds(110))
                if target.frames > before { break }
            }
            XCTAssertGreaterThan(target.frames, before)
            let traffic = expectation(description: "RTP payload counted before detach")
            caller.sampleTraffic { bytes in
                XCTAssertGreaterThan(bytes, 0)
                traffic.fulfill()
            }
            await fulfillment(of: [traffic], timeout: 3)
            try caller.setCamera(false)
            try await Task.sleep(for: .milliseconds(600))
            let stopped = target.frames
            for _ in 0..<5 {
                caller.sendFrame(image)
                try await Task.sleep(for: .milliseconds(110))
            }
            XCTAssertEqual(target.frames, stopped)
        }
        caller.close()
        XCTAssertFalse(caller.send(Data("echo".utf8)))
    }
}

private final class Sink: NSObject, RTCVideoRenderer {
    private var count = 0
    private let lock = NSLock()
    var frames: Int { lock.withLock { count } }
    func setSize(_ size: CGSize) {}
    func renderFrame(_ frame: RTCVideoFrame?) {
        if frame != nil { lock.withLock { count += 1 } }
    }
}

private final class Loopback: NSObject, RTCPeerConnectionDelegate, RTCDataChannelDelegate {
    private var incoming: RTCDataChannel?
    func peerConnection(_ peer: RTCPeerConnection, didOpen channel: RTCDataChannel) {
        incoming = channel
        channel.delegate = self
    }
    func dataChannelDidChangeState(_ channel: RTCDataChannel) {}
    func dataChannel(_ channel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        channel.sendData(buffer)
    }
    func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCIceConnectionState) {}
    func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCSignalingState) {}
    func peerConnection(_ peer: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peer: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peer: RTCPeerConnection) {}
    func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCIceGatheringState) {}
    func peerConnection(_ peer: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    func peerConnection(_ peer: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
}
