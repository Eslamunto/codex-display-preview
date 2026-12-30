import AVFoundation
import XCTest
import WebRTC

@MainActor
private final class SilentAudio: CallRouting {
    var onFailure: ((CallAudio.AudioFailure) -> Void)?
    var permission: @MainActor () async -> Void = {}
    var enabled = false
    private(set) var privateRoute = false
    func requestPermission() async throws { await permission() }
    func prepare(requireHeadset: Bool) throws {
        privateRoute = requireHeadset
        let audio = RTCAudioSession.sharedInstance()
        audio.useManualAudio = true
        audio.isAudioEnabled = false
    }
    func checkRequiredRoute() throws {}
    func begin() throws { enabled = true }
    func stop() { enabled = false }
}

/// URL loading is intercepted at the protocol layer. No microphone, API
/// credential or external connection is involved.
private final class TestSignaling: URLProtocol {
    static var answer: ((URLRequest) async throws -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Task {
            do {
                let (status, body) = try await Self.answer!(request)
                let response = HTTPURLResponse(url: request.url!, statusCode: status,
                                               httpVersion: "HTTP/1.1", headerFields: nil)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: body)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }
    override func stopLoading() {}
    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TestSignaling.self]
        return URLSession(configuration: config)
    }

    static func checkToken(_ request: URLRequest) throws -> String {
        XCTAssertEqual(request.url?.absoluteString, "https://display.invalid/live/v1/session")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let header = try XCTUnwrap(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNotNil(header.wholeMatch(of: #/Bearer [A-Za-z0-9_-]{32,256}/#))
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var block = [UInt8](repeating: 0, count: 128)
            while stream.hasBytesAvailable {
                let count = stream.read(&block, maxLength: block.count)
                if count <= 0 { break }
                body.append(contentsOf: block.prefix(count))
            }
        }
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: body), ["check": "authorization"])
        return String(header.dropFirst("Bearer ".count))
    }
}

private final class FakeConference: NSObject, RTCPeerConnectionDelegate, RTCDataChannelDelegate {
    private var channel: RTCDataChannel?
    private var peer: RTCPeerConnection?
    private var factory: RTCPeerConnectionFactory?
    private let lock = NSLock()
    private var log: [[String: Any]] = []
    var events: [[String: Any]] { lock.withLock { log } }

    func answer(_ request: URLRequest) async throws -> (Int, Data) {
        XCTAssertEqual(request.url?.absoluteString, "https://display.invalid/live/v1/session")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + String(repeating: "T", count: 40))
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var block = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&block, maxLength: block.count)
                if read <= 0 { break }
                body.append(contentsOf: block[0..<read])
            }
        }
        let json = try JSONDecoder().decode([String: String].self, from: body)
        let sdp = try XCTUnwrap(json["sdp"])
        XCTAssertEqual(json.keys.count, 1)
        let factory = RTCPeerConnectionFactory(
            encoderFactory: RTCDefaultVideoEncoderFactory(), decoderFactory: RTCDefaultVideoDecoderFactory()
        )
        self.factory = factory
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let peer = try XCTUnwrap(factory.peerConnection(with: config, constraints: constraints, delegate: self))
        self.peer = peer
        try await peer.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: sdp))
        let answer = try await peer.answer(for: constraints)
        try await peer.setLocalDescription(answer)
        for _ in 0..<200 where peer.iceGatheringState != .complete {
            try await Task.sleep(for: .milliseconds(50))
        }
        let text = try XCTUnwrap(peer.localDescription?.sdp)
        return (201, try JSONEncoder().encode(["sdp": text]))
    }

    func send(_ data: String) {
        let channel = lock.withLock { self.channel }
        XCTAssertEqual(channel?.sendData(RTCDataBuffer(data: Data(data.utf8), isBinary: false)), true)
    }
    func close() {
        peer?.close()
        peer = nil
    }
    func peerConnection(_ peer: RTCPeerConnection, didOpen channel: RTCDataChannel) {
        lock.withLock { self.channel = channel }
        channel.delegate = self
        XCTAssertEqual(channel.label, "oai-events")
        send(#"{"type":"session.started"}"#)
    }
    func dataChannelDidChangeState(_ channel: RTCDataChannel) {}
    func dataChannel(_ channel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard let event = try? JSONSerialization.jsonObject(with: buffer.data) as? [String: Any] else {
            return XCTFail("Invalid data channel command")
        }
        lock.withLock { log.append(event) }
        if event["type"] as? String == "session.close" {
            send(#"{"type":"session.closed","reason":"close_requested","usage":{"seconds":10}}"#)
        }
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

final class LiveControllerTests: XCTestCase {
    private let broker = URL(string: "https://display.invalid/live")!
    private let token = String(repeating: "T", count: 40)

    func testRejectInvalidCredentials() {
        XCTAssertThrowsError(try LiveOffer(broker: URL(string: "http://example.org")!, token: token))
        XCTAssertThrowsError(try LiveOffer(broker: URL(string: "https://test:pass@example.org")!, token: token))
        XCTAssertThrowsError(try LiveOffer(broker: broker, token: "weak"))
        XCTAssertThrowsError(try LiveOffer(broker: broker, token: "sk-" + token))
    }

    func testAuthorizationCheckNeverSendsAnOfferOrAcceptsOrdinaryHealthResponses() async throws {
        let session = TestSignaling.session()
        defer { TestSignaling.answer = nil; session.invalidateAndCancel() }
        let offer = try LiveOffer(broker: broker, token: token)
        TestSignaling.answer = { [token] request in
            XCTAssertEqual(try TestSignaling.checkToken(request), token)
            return (200, Data(#"{"authorized":true}"#.utf8))
        }
        try await offer.checkAuthorization(session: session)
        for (status, payload, expected) in [
            (401, "{}", LiveError.authorization),
            (503, #"{"error":"live_gateway_disabled"}"#, .gatewayDisabled),
            (200, #"{"status":"ok"}"#, .protocolFailure),
            (200, #"{"authorized":false}"#, .protocolFailure),
            (201, #"{"sdp":"v=0"}"#, .protocolFailure),
        ] {
            TestSignaling.answer = { _ in (status, Data(payload.utf8)) }
            do {
                try await offer.checkAuthorization(session: session)
                XCTFail("Only a successful device authorization should pass.")
            } catch let error as LiveError {
                XCTAssertEqual(error.localizedDescription, expected.localizedDescription)
            }
        }
    }

    func testLegacyMacAuthorizationRequiresAFreshNegativeControlWithoutSDP() async throws {
        let session = TestSignaling.session()
        defer { TestSignaling.answer = nil; session.invalidateAndCancel() }
        let offer = try LiveOffer(broker: broker, token: token)
        var tokens: [String] = []
        TestSignaling.answer = { [token] request in
            let supplied = try TestSignaling.checkToken(request)
            tokens.append(supplied)
            if supplied == token { return (400, Data(#"{"error":"invalid_offer"}"#.utf8)) }
            return (401, Data(#"{"error":"unauthorized"}"#.utf8))
        }
        try await offer.checkAuthorization(session: session, allowLegacyMac: true)
        try await offer.checkAuthorization(session: session, allowLegacyMac: true)
        XCTAssertEqual(tokens.count, 4)
        XCTAssertEqual(tokens.filter { $0 == token }.count, 2)
        XCTAssertEqual(Set(tokens).count, 3)
    }

    func testLegacyMacAuthorizationRejectsAmbiguousControlResponses() async throws {
        let session = TestSignaling.session()
        defer { TestSignaling.answer = nil; session.invalidateAndCancel() }
        let offer = try LiveOffer(broker: broker, token: token)
        for (status, payload) in [
            (400, #"{"error":"invalid_offer"}"#), (401, "{}"), (401, #"{"error":"different"}"#),
            (401, #"{"error":"unauthorized","extra":"value"}"#), (403, #"{"error":"unauthorized"}"#),
            (200, #"{"authorized":true}"#), (503, #"{"error":"live_gateway_disabled"}"#),
        ] {
            var attempts = 0
            TestSignaling.answer = { [token] request in
                let supplied = try TestSignaling.checkToken(request)
                attempts += 1
                if supplied == token { return (400, Data(#"{"error":"invalid_offer"}"#.utf8)) }
                return (status, Data(payload.utf8))
            }
            do {
                try await offer.checkAuthorization(session: session, allowLegacyMac: true)
                XCTFail("An ambiguous control must not authorize a call.")
            } catch LiveError.checkUnavailable {}
            XCTAssertEqual(attempts, 2)
        }
    }

    func testLegacyMacAuthorizationDoesNotProbeOtherServersOrOrdinaryErrors() async throws {
        let session = TestSignaling.session()
        defer { TestSignaling.answer = nil; session.invalidateAndCancel() }
        let legacy = #"{"error":"invalid_offer"}"#
        let cases: [(URL, Bool, Int, String, LiveError)] = [
            (broker, false, 400, legacy, .checkUnavailable),
            (URL(string: "https://display.invalid")!, true, 400, legacy, .checkUnavailable),
            (broker, true, 400, #"{"error":"invalid_offer","extra":"value"}"#, .checkUnavailable),
            (broker, true, 400, #"{"error":"invalid_json"}"#, .checkUnavailable),
            (broker, true, 401, #"{"error":"unauthorized"}"#, .authorization),
            (broker, true, 503, #"{"error":"live_gateway_disabled"}"#, .gatewayDisabled),
        ]
        for (address, enabled, status, payload, expected) in cases {
            let offer = try LiveOffer(broker: address, token: token)
            var attempts = 0
            TestSignaling.answer = { _ in
                attempts += 1
                return (status, Data(payload.utf8))
            }
            do {
                if enabled { try await offer.checkAuthorization(session: session, allowLegacyMac: true) }
                else { try await offer.checkAuthorization(session: session) }
                XCTFail("Expected the first request to fail.")
            } catch let error as LiveError {
                XCTAssertEqual(error.localizedDescription, expected.localizedDescription)
            }
            XCTAssertEqual(attempts, 1)
        }
    }

    func testDisabledMacGatewayHasSeparateRecoveryFromTokenAndProviderErrors() async throws {
        let session = TestSignaling.session()
        defer {
            TestSignaling.answer = nil
            session.invalidateAndCancel()
        }
        let offer = try LiveOffer(broker: broker, token: token)
        let cases: [(Int, String, LiveError)] = [
            (503, "live_gateway_disabled", .gatewayDisabled),
            (503, "live_access", .provider),
            (502, "live_unreachable", .providerUnreachable),
            (401, "unauthorized", .authorization),
            (401, "live_gateway_disabled", .authorization),
        ]
        for (status, code, expected) in cases {
            TestSignaling.answer = { _ in (status, try JSONEncoder().encode(["error": code])) }
            do {
                _ = try await offer.exchange(sdp: "synthetic", session: session)
                XCTFail("Expected a setup or authorization failure.")
            } catch let error as LiveError {
                XCTAssertEqual(error.localizedDescription, expected.localizedDescription)
            }
        }
        XCTAssertTrue(LiveError.gatewayDisabled.localizedDescription.contains("Start Live"))
        XCTAssertFalse(LiveError.gatewayDisabled.localizedDescription.contains("token"))
    }

    func testDeviceCheckAndCallFailuresPointToTheCorrectService() async throws {
        let session = TestSignaling.session()
        defer { TestSignaling.answer = nil; session.invalidateAndCancel() }
        let offer = try LiveOffer(broker: broker, token: token)
        for (check, status, code, expected) in [
            (true, 502, "broker_unavailable", "Mac"),
            (true, 502, "invalid_broker_response", "Mac"),
            (false, 503, "quota_unavailable", "counter"),
            (false, 429, "start_limit", "five seconds"),
            (false, 429, "live_limit", "OpenAI"),
            (false, 502, "live_unreachable", "reach OpenAI"),
        ] {
            TestSignaling.answer = { _ in (status, try JSONEncoder().encode(["error": code])) }
            do {
                if check { try await offer.checkAuthorization(session: session) }
                else { _ = try await offer.exchange(sdp: "fixture", session: session) }
                XCTFail("Expected a failure")
            } catch let error as LiveError {
                XCTAssertTrue(error.localizedDescription.contains(expected), code)
                if check { XCTAssertFalse(error.localizedDescription.contains("OpenAI")) }
            }
        }
    }

    func testGroupingKeepsWhitespaceAndSortsUsingAudioClock() throws {
        var words = LiveCaptions()
        func say(_ word: String, _ start: Int) throws -> String? {
            let data = try JSONSerialization.data(withJSONObject: [
                "type": "session.input_transcript.delta", "delta": word, "start_ms": start, "end_ms": start + 100,
            ])
            return words.append(try JSONDecoder().decode(LiveEvent.self, from: data))
        }
        XCTAssertEqual(try say("What", 0), "What")
        XCTAssertEqual(try say(" this?", 400), "What this?")
        XCTAssertEqual(try say(" is", 200), "What is this?")
        XCTAssertEqual(try say("Again", 3200), "Again")
        XCTAssertEqual(words.caption(until: 400), "What is this?")
    }

    @MainActor
    func testFullHandshakeCaptionsReviewResultAndClose() async throws {
        let remote = FakeConference()
        let session = TestSignaling.session()
        TestSignaling.answer = remote.answer
        defer {
            TestSignaling.answer = nil
            remote.close()
            session.invalidateAndCancel()
        }
        let audio = SilentAudio()
        let controller = LiveController(newAudio: { audio })
        let result = expectation(description: "Review before action")
        var output = ""
        controller.onDelegation = { task in
            XCTAssertEqual(task, "Draft a list.")
            result.fulfill()
        }
        controller.onError = { error in XCTFail(error) }
        controller.onReply = { output = $0 }
        try await controller.start(broker: broker, token: token, session: session)
        XCTAssertTrue(controller.isConnected)
        XCTAssertTrue(audio.enabled)
        XCTAssertFalse(controller.videoEnabled)
        controller.setVideoEnabled(true)
        XCTAssertTrue(controller.videoEnabled)
        controller.setVideoEnabled(false)
        XCTAssertTrue(controller.isConnected)
        controller.setMuted(true)
        XCTAssertTrue(controller.isMuted)
        controller.setMuted(false)
        for _ in 0..<50 where remote.events.count < 4 { try await Task.sleep(for: .milliseconds(20)) }
        let commands = remote.events
        let mute = try XCTUnwrap(commands.first { $0["type"] as? String == "session.input_audio.mute" })
        let unmute = try XCTUnwrap(commands.first { $0["type"] as? String == "session.input_audio.unmute" })
        let stale = try XCTUnwrap(mute["event_id"] as? String)
        let current = try XCTUnwrap(unmute["event_id"] as? String)
        XCTAssertNotEqual(stale, current)
        remote.send(#"{"type":"session.input_audio.unmuted","client_event_id":"\#(stale)"}"#)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(controller.isMuted)
        remote.send(#"{"type":"session.input_audio.unmuted","client_event_id":"\#(current)"}"#)
        for _ in 0..<50 where controller.isMuted { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(controller.isMuted)
        remote.send(#"{"type":"session.input_transcript.delta","delta":"Draft a ","start_ms":30,"end_ms":200}"#)
        remote.send(#"{"type":"session.output_transcript.delta","delta":"Okay","start_ms":90,"end_ms":250}"#)
        remote.send(#"{"type":"session.delegation.created","offset_ms":500,"delegation":{"id":"d1","target":"client"}}"#)
        remote.send(#"{"type":"session.input_transcript.delta","delta":"list.","start_ms":200,"end_ms":470}"#)
        remote.send(#"{"type":"session.usage.updated","usage":{"seconds":5}}"#)
        await fulfillment(of: [result], timeout: 3)
        XCTAssertEqual(controller.usageSeconds, 5)
        XCTAssertEqual(output, "Okay")
        XCTAssertFalse(remote.events.contains { $0["type"] as? String == "session.commentary.append" })
        controller.sendResult("Approved draft")
        controller.stop()
        XCTAssertFalse(audio.enabled)
        XCTAssertFalse(controller.isConnected)
        for _ in 0..<80 where !controller.usageConfirmed { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(controller.usageConfirmed)
        XCTAssertEqual(controller.usageSeconds, 10)
        let log = remote.events
        XCTAssertEqual(log.filter { $0["type"] as? String == "session.instructions.append" }.count, 2)
        let message = try XCTUnwrap(log.first { $0["type"] as? String == "session.commentary.append" })
        XCTAssertEqual(message["delegation_id"] as? String, "d1")
        XCTAssertTrue((message["content"] as? String)?.contains("Approved draft") == true)
        XCTAssertEqual(log.last?["type"] as? String, "session.close")
    }

    @MainActor
    func testStoppedCallCannotInterruptRetryDuringMicrophonePermission() async throws {
        try await retryWithLateAudioFailure(duringPermission: true)
    }

    @MainActor
    func testStoppedCallCannotInterruptConnectedRetry() async throws {
        try await retryWithLateAudioFailure(duringPermission: false)
    }

    @MainActor
    private func retryWithLateAudioFailure(duringPermission: Bool) async throws {
        let first = SilentAudio()
        let retry = SilentAudio()
        var next = first
        let controller = LiveController(newAudio: { next })
        var errors: [String] = []
        controller.onError = { errors.append($0) }
        let remote = FakeConference()
        let session = TestSignaling.session()
        TestSignaling.answer = remote.answer

        // Keep the original permission prompt outstanding across an explicit retry.
        let requested = expectation(description: "First microphone request")
        let (permission, approval) = AsyncStream<Void>.makeStream()
        first.permission = {
            requested.fulfill()
            for await _ in permission {}
        }
        let original = Task { [broker, token] in
            try await controller.start(broker: broker, token: token, requireHeadset: true, session: session)
        }
        defer {
            original.cancel()
            approval.finish()
            retry.permission = {}
            controller.stop()
            TestSignaling.answer = nil
            session.invalidateAndCancel()
            remote.close()
        }
        await fulfillment(of: [requested], timeout: 2)
        let queued = try XCTUnwrap(first.onFailure)
        controller.stop()
        XCTAssertFalse(controller.isConnecting || first.enabled)
        next = retry
        if duringPermission {
            retry.permission = {
                queued(.interruption)
                XCTAssertTrue(controller.isConnecting)
                XCTAssertFalse(retry.enabled)
                XCTAssertTrue(errors.isEmpty)
            }
        }
        try await controller.start(broker: broker, token: token, requireHeadset: true, session: session)
        approval.finish()
        do {
            try await original.value
            XCTFail("The cancelled call accepted a late microphone grant.")
        } catch is CancellationError {}
        XCTAssertFalse(first.privateRoute || first.enabled)
        if !duringPermission { queued(.interruption) }
        XCTAssertTrue(errors.isEmpty)
        XCTAssertTrue(controller.isConnected && retry.enabled)

        // Only the current route may terminate this call.
        retry.onFailure?(.route)
        XCTAssertFalse(controller.isConnected || retry.enabled)
        XCTAssertEqual(errors, [CallAudio.AudioFailure.route.localizedDescription])
    }

    @MainActor
    func testDeviceDeniedThenRetryThenRouteFailure() async throws {
        let remote = FakeConference()
        let session = TestSignaling.session()
        defer {
            TestSignaling.answer = nil
            remote.close()
            session.invalidateAndCancel()
        }
        let audio = SilentAudio()
        let controller = LiveController(newAudio: { audio })
        TestSignaling.answer = { _ in (401, Data("secret".utf8)) }
        do {
            try await controller.start(broker: broker, token: token, session: session)
            XCTFail("Device should have been rejected")
        } catch LiveError.authorization {}
        XCTAssertFalse(controller.isConnecting)
        XCTAssertFalse(audio.enabled)
        TestSignaling.answer = remote.answer
        try await controller.start(broker: broker, token: token, session: session)
        controller.setVideoEnabled(true)
        var problem = ""
        controller.onError = { problem = $0 }
        audio.onFailure?(.route)
        XCTAssertFalse(controller.isConnected)
        XCTAssertFalse(controller.videoEnabled)
        XCTAssertFalse(audio.enabled)
        XCTAssertTrue(problem.contains("headset"))
    }
}
