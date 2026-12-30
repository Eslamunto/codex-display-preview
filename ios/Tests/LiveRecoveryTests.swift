#if DEBUG
    import CoreVideo
    import WebRTC
    import XCTest
    @testable import CodexDisplay

    /// Synthetic phone frames, silent audio and a local WebRTC peer. No account,
    /// sensor permission, camera session or provider endpoint is needed.
    @MainActor
    final class LiveRecoveryTests: XCTestCase {
        func testStopHonorsReceiptAlreadyQueuedOnClosingChannel() async throws {
            try await stopDuringChannelClose(video: false, receipt: true)
        }

        func testBackgroundDuringVideoHonorsAlreadyQueuedReceipt() async throws {
            try await stopDuringChannelClose(video: true, receipt: true)
        }

        func testStopWithoutQueuedReceiptNeverConfirmsInterimUsage() async throws {
            try await stopDuringChannelClose(video: false, receipt: false)
        }

        private func stopDuringChannelClose(video: Bool, receipt: Bool) async throws {
            let device = SilentCallDevice()
            let camera = SyntheticPhoneInput()
            let call = try CallFixture(device: device, notifications: NotificationCenter(), phone: camera)
            defer { call.close() }
            let studio = call.studio
            let live = studio.live
            var stops = 0
            var finishes: [Double?] = []
            live.beginMeasurements = {
                .init(traffic: { _ in }, mediaStopped: { stops += 1 }, finish: { finishes.append($0) })
            }
            try await call.connect()
            if video {
                _ = try await shareVideo(studio, camera)
                XCTAssertTrue(live.videoEnabled && studio.finder.sharing)
            }
            XCTAssertTrue(device.enabled)
            let peer = try XCTUnwrap(live.testPeer)
            let (_, channel) = try XCTUnwrap(peer.testDelegateSources)
            let delegate = try XCTUnwrap(channel.delegate)
            func enqueue(_ text: String) {
                delegate.dataChannel(channel, didReceiveMessageWith: RTCDataBuffer(data: Data(text.utf8), isBinary: false))
            }
            // No suspension until Stop. The final message is waiting on the main
            // queue, but the transport can no longer accept a close request.
            enqueue(#"{"type":"session.usage.updated","usage":{"seconds":4}}"#)
            if receipt {
                enqueue(#"{"type":"session.closed","usage":{"seconds":17}}"#)
                enqueue(#"{"type":"session.closed","usage":{"seconds":29}}"#)
            }
            channel.close()
            XCTAssertNotEqual(channel.readyState, .open)
            if video { studio.goPrivate() } else { studio.endCall() }
            XCTAssertFalse(device.enabled || live.videoEnabled || studio.calling || studio.finder.sharing)
            XCTAssertFalse(studio.finder.active)
            XCTAssertNil(camera.frame)
            XCTAssertEqual(stops, 1)
            try await waitUntil { !live.isFinishing }
            await withCheckedContinuation { resume in DispatchQueue.main.async { resume.resume() } }
            XCTAssertEqual(finishes, [receipt ? 17 : nil])
            XCTAssertEqual(live.usageConfirmed, receipt)
            XCTAssertEqual(live.finalUsageUnavailable, !receipt)
            XCTAssertEqual(device.activations, 1)
            XCTAssertNil(studio.alert)
            XCTAssertNil(live.testPeer)
        }

        func testSessionMustStartBeforeCaptionsOrTaskProposals() async throws {
            let call = try CallFixture(device: SilentCallDevice(), notifications: NotificationCenter())
            let studio = call.studio
            call.remote.holdStart = true
            let connecting = Task { try await call.connect() }
            defer { connecting.cancel(); call.close() }
            try await waitUntil { call.remote.channelOpened }
            call.remote.transcript("Early question", at: 100)
            call.remote.transcript("Early answer", at: 100, assistant: true)
            call.remote.delegate("premature", at: 400)
            call.remote.startSession()
            try await connecting.value
            call.remote.transcript("Fresh", at: 500)
            try await waitUntil { studio.question.contains("Fresh") }
            try await Task.sleep(for: .milliseconds(750))
            XCTAssertEqual(studio.question, "Fresh")
            XCTAssertTrue(studio.reply.isEmpty && studio.prompt.isEmpty)
            XCTAssertFalse(studio.proposal)
            XCTAssertTrue(call.mac.posts.isEmpty)
            XCTAssertFalse(call.remote.events.contains { $0.type == "session.thinking.append" })
            try await call.finish()
        }

        func testMalformedCloseStopsSharedVideoAndAllowsFreshRetry() async throws {
            try await interrupt("session.closed")
        }

        func testMalformedErrorStopsSharedVideoAndAllowsFreshRetry() async throws {
            try await interrupt("error")
        }

        func testRemoteChannelLossStopsSharedVideoAndAllowsFreshRetry() async throws {
            try await interrupt(nil)
        }

        private func shareVideo(_ studio: Studio, _ phone: SyntheticPhoneInput) async throws
            -> (@MainActor (CVPixelBuffer) -> Void, CVPixelBuffer)
        {
            await studio.finder.start()
            let deliver = try XCTUnwrap(phone.frame)
            var buffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
            let frame = try XCTUnwrap(buffer)
            XCTAssertEqual(CVPixelBufferLockBaseAddress(frame, []), kCVReturnSuccess)
            memset(CVPixelBufferGetBaseAddress(frame), 0x88, CVPixelBufferGetBytesPerRow(frame) * 240)
            CVPixelBufferUnlockBaseAddress(frame, [])
            deliver(frame)
            await studio.finder.startSharing().value
            return (deliver, frame)
        }

        private func interrupt(_ terminal: String?) async throws {
            let device = SilentCallDevice()
            let phone = SyntheticPhoneInput()
            let call = try CallFixture(device: device, notifications: NotificationCenter(), phone: phone)
            let studio = call.studio
            defer { call.close() }
            try await call.connect()
            let (deliver, frame) = try await shareVideo(studio, phone)
            let track = try XCTUnwrap(call.remote.video)
            let sink = FrameCounter()
            track.add(sink)
            defer { track.remove(sink) }
            for _ in 0..<25 where sink.count < 2 {
                deliver(frame)
                try await Task.sleep(for: .milliseconds(120))
            }
            XCTAssertGreaterThanOrEqual(sink.count, 2)
            XCTAssertTrue(studio.live.videoEnabled && device.enabled && studio.finder.sharing)
            studio.live.setMuted(true)
            try await waitUntil { call.remote.events.contains { $0.type == "session.input_audio.mute" } }
            if let terminal {
                call.remote.sendInvalidUsage(terminal)
            } else {
                call.remote.dropChannel()
            }
            for _ in 0..<60 where studio.calling { try await Task.sleep(for: .milliseconds(50)) }
            guard !studio.calling, !device.enabled, !studio.live.videoEnabled, !studio.finder.active else {
                return XCTFail("Loss of the session left Live or its media active.")
            }
            XCTAssertTrue(studio.live.finalUsageUnavailable)
            XCTAssertNotNil(studio.alert)
            XCTAssertFalse(studio.live.isMuted || studio.live.usageConfirmed || studio.finder.sharing)
            XCTAssertNil(phone.frame)
            deliver(frame)
            XCTAssertNil(studio.finder.image)
            XCTAssertFalse(studio.live.sendFrame(frame))
            XCTAssertEqual(device.activations, 1)
            XCTAssertTrue(call.mac.posts.isEmpty)

            // A fresh local offer is required. No old frame or mute may resume.
            let old = call.remote
            call.remote = LocalConference()
            studio.alert = nil
            try await call.connect()
            old.close()
            call.remote.transcript("Fresh answer", at: 100, assistant: true)
            try await waitUntil { studio.reply == "Fresh answer" }
            XCTAssertEqual(device.activations, 2)
            XCTAssertTrue(studio.live.isConnected && device.enabled)
            XCTAssertFalse(studio.live.finalUsageUnavailable)
            XCTAssertFalse(studio.live.isMuted || studio.live.videoEnabled || studio.finder.active)
            XCTAssertFalse(studio.live.sendFrame(frame))
            try await call.finish()
        }

        func testEndingCallBlocksStartUntilReceiptArrives() async throws {
            let call = try CallFixture(device: SilentCallDevice(), notifications: NotificationCenter())
            defer { call.close() }
            call.remote.holdReceipt = true
            let studio = call.studio
            try await call.connect()
            studio.endCall()
            try await waitUntil { call.remote.events.last?.type == "session.close" }
            XCTAssertTrue(studio.live.isFinishing)
            await studio.startCall()
            XCTAssertFalse(studio.settings, "Start must be unavailable while waiting for the prior receipt.")
            call.remote.sendReceipt()
            try await waitUntil { studio.live.usageConfirmed }
            XCTAssertNil(studio.alert)
            XCTAssertFalse(studio.live.isFinishing || studio.live.finalUsageUnavailable)
            await studio.startCall()
            XCTAssertTrue(studio.settings)
        }

        func testLostReceiptReleasesStartWithoutRestartingMedia() async throws {
            let device = SilentCallDevice()
            let call = try CallFixture(device: device, notifications: NotificationCenter())
            defer { call.close() }
            call.remote.holdReceipt = true
            let studio = call.studio
            try await call.connect()
            studio.endCall()
            XCTAssertFalse(device.enabled || studio.calling)
            try await waitUntil { studio.liveState.contains("Final usage unavailable") }
            XCTAssertFalse(studio.live.usageConfirmed || studio.live.isFinishing)
            XCTAssertTrue(studio.live.finalUsageUnavailable)
            XCTAssertEqual(device.activations, 1)
            await studio.startCall()
            XCTAssertTrue(studio.settings)
        }

        func testInvalidReceiptEndsWaitWithoutInventingUsage() async throws {
            let call = try CallFixture(device: SilentCallDevice(), notifications: NotificationCenter())
            defer { call.close() }
            call.remote.holdReceipt = true
            try await call.connect()
            let live = call.studio.live
            call.studio.endCall()
            try await waitUntil { call.remote.events.last?.type == "session.close" }
            XCTAssertTrue(live.isFinishing)
            call.remote.sendInvalidUsage("session.closed")
            for _ in 0..<60 where live.isFinishing { try await Task.sleep(for: .milliseconds(25)) }
            XCTAssertFalse(live.isFinishing || live.usageConfirmed)
            XCTAssertTrue(live.finalUsageUnavailable)
            XCTAssertNil(call.studio.alert)
            XCTAssertTrue(call.studio.liveState.contains("Final usage unavailable"))
        }

        func testSilentPeerTimesOutBeforeMicrophoneAndCanRetry() async throws {
            let device = SilentCallDevice()
            let call = try CallFixture(device: device, notifications: NotificationCenter())
            defer { call.close() }
            call.remote.holdStart = true
            let started = ContinuousClock.now
            do {
                try await call.connect()
                XCTFail("Peer never confirmed the session.")
            } catch LiveError.network {}
            XCTAssertTrue(call.remote.channelOpened)
            XCTAssertGreaterThanOrEqual(started.duration(to: .now), .seconds(15))
            XCTAssertEqual(device.activations, 0)
            XCTAssertFalse(call.studio.calling || device.enabled || call.studio.live.isFinishing)
            call.remote.close()
            call.remote = LocalConference()
            try await call.connect()
            XCTAssertEqual(device.activations, 1)
            try await call.finish()
        }

        func testStalledSessionCanBeCancelledBeforeStartAndRetried() async throws {
            let device = SilentCallDevice()
            let call = try CallFixture(device: device, notifications: NotificationCenter())
            let studio = call.studio
            let stalled = call.remote
            stalled.holdStart = true
            let connecting = Task { try await call.connect() }
            defer { connecting.cancel(); stalled.close(); call.close() }
            try await waitUntil { stalled.channelOpened }
            XCTAssertTrue(studio.live.isConnecting)
            studio.endCall()
            XCTAssertFalse(device.enabled || studio.calling)
            call.remote = LocalConference()
            try await call.connect()
            do {
                try await connecting.value
                XCTFail("Stopped session completed during retry.")
            } catch is CancellationError {}
            XCTAssertEqual(device.activations, 1)
            XCTAssertTrue(studio.live.isConnected)
            try await call.finish()
        }
    }
#endif
