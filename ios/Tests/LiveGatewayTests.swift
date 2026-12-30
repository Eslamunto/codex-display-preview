#if DEBUG
    import CoreVideo
    import XCTest
    import WebRTC
    @testable import CodexDisplay

    #if targetEnvironment(simulator)

    /// Run with "npm run test:ios -- --live-gateway" from server/. The opt-in
    /// harness creates a fresh app container and the pinned Mac gateway. Its
    /// broker intercepts provider requests and uses a second native peer.
    final class LiveGatewayTests: XCTestCase {
        struct Fixture: Decodable {
            let address, code, token, relayToken: String
            let relayPort: Int

            @MainActor
            func answer(using remote: LocalConference) async throws {
                let session = URLSession(
                    configuration: .ephemeral, delegate: LiveOffer.RejectRedirects(), delegateQueue: nil)
                defer { session.invalidateAndCancel() }
                func request(_ path: String) -> URLRequest {
                    var request = URLRequest(
                        url: URL(string: "http://127.0.0.1:\(relayPort)/\(path)")!, timeoutInterval: 20)
                    request.setValue("Bearer " + relayToken, forHTTPHeaderField: "Authorization")
                    return request
                }
                let (data, response) = try await session.data(for: request("offer"))
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                    let sdp = String(data: data, encoding: .utf8), sdp.hasPrefix("v=0")
                else { throw URLError(.badServerResponse) }
                let answer = try await remote.answer(sdp)
                var post = request("answer")
                post.httpMethod = "POST"
                post.setValue("application/sdp", forHTTPHeaderField: "Content-Type")
                post.httpBody = Data(answer.utf8)
                let (_, result) = try await session.data(for: post)
                XCTAssertEqual((result as? HTTPURLResponse)?.statusCode, 204)
            }
        }

        @MainActor
        func testPinnedMacGateway() async throws {
            let path = URL.documentsDirectory.appendingPathComponent(".testGateway")
            guard Bundle.main.bundleIdentifier?.hasPrefix("app.codexdisplay.bridge") == true,
                FileManager.default.fileExists(atPath: path.path)
            else {
                throw XCTSkip("Use npm run test:ios -- --live-gateway in server/.")
            }
            let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: path))
            try FileManager.default.removeItem(at: path)
            guard Vault.load("mac") == nil, Vault.load("live") == nil,
                UserDefaults.standard.object(forKey: "pendingTask") == nil
            else {
                return XCTFail("Expected a fresh simulator test bundle.")
            }

            let remote = LocalConference()
            let route = SilentRoute()
            let studio = Studio(live: LiveController(newAudio: { route }))
            let glasses = studio.glasses
            addTeardownBlock { await glasses.removeMock() }
            defer {
                studio.goPrivate()
                remote.close()
                try? Vault.save(nil, as: "live")
                try? Vault.save(nil, as: "mac")
            }

            var phase = "certificate pinning"
            do {
                let details = try PairDetails(fixture.address, code: fixture.code)
                let endpoint = details.endpoint
                let pin = try XCTUnwrap(endpoint.pin)
                let mismatch = (pin.first == "0" ? "1" : "0") + String(pin.dropFirst())
                let bad = try Endpoint(endpoint.origin.absoluteString, pin: mismatch)
                do {
                    _ = try await MacBridge(bad).projects()
                    return XCTFail("An invalid certificate pin reached the bridge.")
                } catch is URLError {}

                phase = "independent credentials"
                try await studio.desk.pair(address: fixture.address, code: fixture.code)
                XCTAssertTrue(studio.desk.connected)
                let mac = try XCTUnwrap(studio.desk.credential)
                do {
                    _ = try await MacBridge(endpoint, token: fixture.token).projects()
                    return XCTFail("A Live credential accessed a Mac project.")
                } catch BridgeError.unauthorized {}
                let probe = NetworkGuard(endpoint: endpoint).session()
                defer { probe.invalidateAndCancel() }
                do {
                    let offer = try LiveOffer(broker: endpoint.origin.appendingPathComponent("live"), token: mac.token)
                    _ = try await offer.exchange(sdp: "unauthorized", session: probe)
                    return XCTFail("The gateway accepted Mac task authorization for Live.")
                } catch LiveError.authorization {}

                phase = "saved Live route"
                // No request to the independent host. A new Studio reads the real
                // disposable Keychain item with an intentionally stale preference.
                try studio.connectLive(address: "https://independent.invalid", token: fixture.token, throughMac: false)
                UserDefaults.standard.set(true, forKey: "liveProxy")
                let independent = Studio()
                XCTAssertTrue(independent.liveAuth != nil && !independent.livePath, "Independent route changed on restore.")
                try studio.forgetLive()
                for throughMac in [true, false] {
                    XCTAssertThrowsError(try studio.connectLive(
                        address: "https://independent.invalid", token: " " + mac.token + " ", throughMac: throughMac
                    ), "Mac project access must never be saved as a Live token.")
                    XCTAssertTrue(Vault.load("live") == nil, "Project credential reached the Live Keychain item.")
                }
                phase = "rejected Live credential and retry"
                try studio.connectLive(address: "", token: String(repeating: "X", count: 40), throughMac: true)
                await studio.startCall()
                XCTAssertFalse(studio.calling)
                XCTAssertEqual(studio.alert, LiveError.authorization.localizedDescription)
                phase = "native Live handshake"
                try studio.connectLive(address: "", token: fixture.token, throughMac: true)
                // The test broker permits just one session. A token check must leave it available.
                try await studio.checkLiveAuthorization()
                XCTAssertTrue(studio.liveTokenChecked)
                XCTAssertNil(studio.alert, "A verified device token must clear the previous rejection before a call.")
                UserDefaults.standard.removeObject(forKey: "liveProxy")
                let restored = Studio()
                guard restored.liveAuth != nil, restored.livePath else {
                    return XCTFail("Losing preferences detached Live from the paired Mac.")
                }
                try await restored.checkLiveAuthorization()
                XCTAssertTrue(restored.liveTokenChecked)
                // A real token check against the disposable Mac broker cannot
                // resolve a provider warning. The following local call can.
                studio.live.onError?(LiveError.providerLimit.localizedDescription)
                try await studio.checkLiveAuthorization()
                XCTAssertEqual(studio.alert, LiveError.providerLimit.localizedDescription)
                let provider = Task { try await fixture.answer(using: remote) }
                defer { provider.cancel() }
                await studio.startCall()
                guard studio.live.isConnected else {
                    return XCTFail("Did not reach session.started. " + (studio.alert ?? ""))
                }
                try await provider.value
                XCTAssertFalse(studio.liveTokenChecked)
                XCTAssertNil(studio.alert, "A successful retry must clear the previous Live warning.")
                XCTAssertFalse(studio.live.videoEnabled)
                phase = "DAT video delivery"
                let track = try XCTUnwrap(remote.video)
                let frames = FrameCounter()
                track.add(frames)
                defer { track.remove(frames) }
                await glasses.enableMock()
                guard glasses.connected, glasses.mockDisplay != nil else { return XCTFail("No simulated Display.") }
                studio.selectCamera(.glasses)
                XCTAssertEqual(studio.finder.source, .phone)
                XCTAssertTrue(studio.live.isConnected)
                XCTAssertFalse(studio.live.videoEnabled)
                route.headsetConnected = true
                studio.selectCamera(.glasses)
                XCTAssertTrue(route.privateRoute)
                guard studio.finder.source == .glasses else { return XCTFail("Glasses camera unavailable.") }
                await studio.finder.start()
                try await waitUntil { studio.finder.image != nil }
                XCTAssertEqual(frames.count, 0)
                await studio.finder.startSharing().value
                try await waitUntil { frames.count >= 2 }
                studio.finder.stop()
                XCTAssertFalse(studio.live.videoEnabled)
                XCTAssertTrue(studio.live.isConnected)

                phase = "voice session data after stopping video"
                remote.transcript("Are you still there?", at: 100)
                remote.transcript("Still connected.", at: 500, assistant: true)
                try await waitUntil { studio.question == "Are you still there?" && studio.reply == "Still connected." }
                studio.endCall()
                try await waitUntil { studio.live.usageConfirmed }
                XCTAssertEqual(studio.live.usageSeconds, 10)
                XCTAssertNil(studio.alert)
                try studio.forgetLive()
                try await studio.desk.forget()
                XCTAssertTrue(Vault.load("mac") == nil && Vault.load("live") == nil)
                do {
                    _ = try await MacBridge(endpoint, token: mac.token).projects()
                    XCTFail("The revoked test pairing could still read projects.")
                } catch BridgeError.unauthorized {}
            } catch {
                // Do not print SDP, network addresses or credentials.
                XCTFail("Gateway check failed during \(phase), error code \((error as NSError).code).")
            }
        }
    }
    #endif

    final class FrameCounter: NSObject, RTCVideoRenderer {
        private let lock = NSLock()
        private var decoded = 0
        private var lastFrameAt = 0.0
        var count: Int { lock.withLock { decoded } }
        var lastDelivery: Double { lock.withLock { lastFrameAt } }
        func setSize(_ size: CGSize) {}
        func renderFrame(_ frame: RTCVideoFrame?) {
            guard let frame, frame.width > 0, frame.height > 0 else { return }
            lock.withLock {
                decoded += 1
                lastFrameAt = ProcessInfo.processInfo.systemUptime
            }
        }
    }

    /// The app's WebRTC encoder and decoder exchange generated pixels on
    /// the same device. Signaling stays in memory and audio hardware stays off.
    final class NativeVideoTests: XCTestCase {
        @MainActor
        func testSyntheticVideoStopsAndRestartsWithoutOpeningSensors() async throws {
            let audio = RTCAudioSession.sharedInstance()
            let manual = audio.useManualAudio
            let enabled = audio.isAudioEnabled
            audio.useManualAudio = true
            audio.isAudioEnabled = false
            defer {
                audio.isAudioEnabled = enabled
                audio.useManualAudio = manual
            }

            let peer = MediaPeer()
            let remote = LocalConference()
            defer {
                peer.close()
                remote.close()
            }
            let ready = expectation(description: "Local data channel established")
            let ended = expectation(description: "Data channel still works with video off")
            peer.onMessage = { data in
                let type = (try? JSONDecoder().decode(LocalConference.Command.self, from: data))?.type
                if type == "session.started" { ready.fulfill() }
                if type == "session.closed" { ended.fulfill() }
            }
            let offer = try await peer.offer(channelLabel: "oai-events")
            let answer = try await remote.answer(offer)
            try await peer.accept(answer)
            await fulfillment(of: [ready], timeout: 6)
            let video = try XCTUnwrap(remote.video)
            let sink = FrameCounter()
            video.add(sink)
            defer { video.remove(sink) }
            var buffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, 640, 480, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
            let image = try XCTUnwrap(buffer)
            XCTAssertEqual(CVPixelBufferLockBaseAddress(image, []), kCVReturnSuccess)
            memset(CVPixelBufferGetBaseAddress(image), 0x88, CVPixelBufferGetBytesPerRow(image) * 480)
            CVPixelBufferUnlockBaseAddress(image, [])

            // Report measured time, without imposing an arbitrary device threshold.
            var longestStop = 0.0
            var longestGap = 0.0
            var latestDelivery = 0.0
            let monitor = Task { @MainActor in
                var previous = ProcessInfo.processInfo.systemUptime
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
                    let now = ProcessInfo.processInfo.systemUptime
                    longestGap = max(longestGap, now - previous)
                    previous = now
                }
            }
            defer { monitor.cancel() }
            for _ in 0..<3 {
                let initial = sink.count
                try peer.setCamera(true)
                for _ in 0..<35 where sink.count < initial + 2 {
                    peer.sendFrame(image)
                    try await Task.sleep(for: .milliseconds(115))
                }
                XCTAssertGreaterThanOrEqual(sink.count, initial + 2)
                let began = ProcessInfo.processInfo.systemUptime
                try peer.setCamera(false)
                let detached = ProcessInfo.processInfo.systemUptime
                longestStop = max(longestStop, detached - began)
                XCTAssertFalse(peer.sendFrame(image), "Stop must reject the very next frame.")
                // Allow already-encoded frames to drain before the negative check.
                try await Task.sleep(for: .milliseconds(600))
                let stopped = sink.count
                latestDelivery = max(latestDelivery, sink.lastDelivery - detached)
                for _ in 0..<5 {
                    XCTAssertFalse(peer.sendFrame(image))
                    try await Task.sleep(for: .milliseconds(115))
                }
                XCTAssertEqual(sink.count, stopped)
            }
            XCTAssertFalse(audio.isAudioEnabled)
            XCTAssertTrue(peer.send(Data(#"{"type":"session.close"}"#.utf8)))
            await fulfillment(of: [ended], timeout: 5)
            monitor.cancel()
            await monitor.value
            print("CVLoopback stopUs=\(Int(longestStop * 1e6)) gapUs=\(Int(longestGap * 1e6)) lastDeliveryUs=\(Int(latestDelivery * 1e6))")
        }
    }
#endif
