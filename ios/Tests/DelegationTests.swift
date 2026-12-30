#if DEBUG
    import AVFoundation
    import XCTest
    import WebRTC
    @testable import CodexDisplay

    #if targetEnvironment(simulator)

    /// Keep only the source of each decoded frame. The DAT card has bright text
    /// and dark margins. Each phone phase uses a different solid gray.
    private final class CameraFrames: NSObject, RTCVideoRenderer {
        enum Source: Equatable {
            case firstPhone, glasses, privatePhone, returnedPhone, unknown
        }
        private let lock = NSLock()
        private var sources: [Source] = []
        var decoded: [Source] { lock.withLock { sources } }

        func setSize(_ size: CGSize) {}
        func renderFrame(_ frame: RTCVideoFrame?) {
            guard let frame, frame.width > 0, frame.height > 0 else { return }
            let image = frame.buffer.toI420()
            var low = 255
            var high = 0
            for row in 1..<12 {
                let offset = row * Int(image.height) / 12 * Int(image.strideY)
                for column in 1..<12 {
                    let y = Int(image.dataY[offset + column * Int(image.width) / 12])
                    low = min(low, y)
                    high = max(high, y)
                }
            }
            // WebRTC may render black when a video track is disabled.
            guard high > 30 else { return }
            let source: Source
            if low < 85 && high > 180 {
                source = .glasses
            } else if high - low <= 12 {
                // Allow for full-range to video-range conversion and compression.
                switch (low + high) / 2 {
                case 80...112: source = .firstPhone
                case 128...158: source = .privatePhone
                case 172...205: source = .returnedPhone
                default: source = .unknown
                }
            } else {
                source = .unknown
            }
            lock.withLock { sources.append(source) }
        }
    }

    /// The real Studio, TaskDesk, LiveController and two native WebRTC peers run
    /// inside the test process. Only the audio hardware and HTTP services are fake.
    final class DelegationTests: XCTestCase {
        @MainActor
        func testHeadsetRemovalWhileAwaitingAnswerCancelsLiveBeforeAudioStarts() async throws {
            let center = NotificationCenter()
            let device = SilentCallDevice()
            let call = try CallFixture(device: device, notifications: center)
            defer { call.close() }
            do {
                try await call.connect {
                    // Reconnection already restored the old UID before the event.
                    center.post(
                        name: AVAudioSession.routeChangeNotification, object: nil,
                        userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
                    XCTAssertFalse(call.studio.calling)
                }
                XCTFail("A late SDP answer started an interrupted call.")
            } catch is CancellationError {}
            XCTAssertFalse(call.studio.calling || device.enabled)
            XCTAssertEqual(device.activations, 0)
            XCTAssertNotNil(call.studio.alert)
        }

        @MainActor
        func testUnreportedHeadsetSwapRejectsAnswerBeforeAcceptingRemoteMedia() async throws {
            let device = SilentCallDevice()
            let call = try CallFixture(device: device, notifications: NotificationCenter())
            defer { call.close() }
            do {
                try await call.connect { device.headsetOutputs = ["B"] }
                XCTFail("The replaced headset accepted the call.")
            } catch CallAudio.AudioFailure.route {}
            XCTAssertFalse(call.studio.calling || device.enabled)
            XCTAssertEqual(device.activations, 0)
            XCTAssertFalse(call.remote.channelOpened)
        }

        @MainActor
        func testReplacedLiveMicrophoneStopsMockVideoAndClearsPreview() async throws {
            let center = NotificationCenter()
            let device = SilentCallDevice()
            let call = try CallFixture(device: device, notifications: center)
            defer { call.close() }
            try await call.connect()
            let studio = call.studio
            let glasses = studio.glasses
            addTeardownBlock { await glasses.removeMock() }
            await glasses.enableMock()
            studio.selectCamera(.glasses)
            await studio.finder.start()
            try await waitUntil { studio.finder.image != nil }
            let track = try XCTUnwrap(call.remote.video)
            let frames = FrameCounter()
            track.add(frames)
            defer { track.remove(frames) }
            await studio.finder.startSharing().value
            try await waitUntil { frames.count >= 2 }
            XCTAssertTrue(studio.live.videoEnabled && device.enabled)
            device.inputIDs = ["replacement"]
            center.post(name: AVAudioSession.routeChangeNotification, object: nil)
            XCTAssertFalse(device.enabled || studio.calling || studio.live.videoEnabled || studio.finder.active)
            XCTAssertNil(studio.finder.image)
            XCTAssertFalse(glasses.cameraInUse)
            XCTAssertNotNil(studio.alert)
            device.inputIDs = ["mic"]
            center.post(name: AVAudioSession.routeChangeNotification, object: nil)
            await Task.yield()
            XCTAssertFalse(device.enabled || studio.calling || studio.finder.sharing)
            XCTAssertEqual(device.activations, 1)
        }

        @MainActor
        func testTrialStartedDuringVideoMarksMissingBaseline() async throws {
            let call = try CallFixture()
            defer { call.close() }
            try await call.connect()
            let studio = call.studio
            let glasses = studio.glasses
            addTeardownBlock { await glasses.removeMock() }
            await glasses.enableMock()
            studio.finder.select(.glasses)
            await studio.finder.start()
            try await waitUntil { studio.finder.image != nil }
            await studio.finder.startSharing().value
            XCTAssertTrue(studio.live.videoEnabled)
            studio.log.start()
            studio.finder.stop()
            try await call.finish()
            studio.log.stop()
            let report = studio.log.report
            XCTAssertTrue(report.contains("Trial started during call"))
            XCTAssertTrue(report.contains("Trial started during Glasses capture"))
            XCTAssertFalse(report.contains("est. $"))
            XCTAssertFalse(report.contains("trial ended during call"))
        }

        @MainActor
        func testLateUsageStaysWithTheTrialThatStartedTheCall() async throws {
            let call = try CallFixture()
            defer { call.close() }
            let log = call.studio.log
            log.start()
            call.remote.holdReceipt = true
            try await call.connect()
            call.studio.endCall()
            try await waitUntil { call.remote.events.last?.type == "session.close" }
            log.stop()
            let pending = log.report
            log.start()
            call.remote.sendReceipt()
            try await waitUntil { call.studio.live.usageConfirmed }
            log.stop()
            XCTAssertTrue(pending.contains("usage pending"))
            XCTAssertEqual(log.history.count, 2)
            XCTAssertTrue(log.history[0].contains("No confirmed Live usage"))
            XCTAssertTrue(log.history[0].contains("RTP not used"))
            XCTAssertTrue(log.history[1].contains("Live usage 10.00 s"))
            XCTAssertFalse(log.history[1].contains("usage pending"))
        }

        @MainActor
        func testProviderCloseRecordsUsageEvenWithAnUnexpectedEnd() async throws {
            let call = try CallFixture()
            defer { call.close() }
            let log = call.studio.log
            log.start()
            try await call.connect()
            call.remote.sendReceipt()
            try await waitUntil { call.studio.live.usageConfirmed }
            XCTAssertNotNil(call.studio.alert)
            log.stop()
            XCTAssertTrue(log.report.contains("Live usage 10.00 s"))
        }

        @MainActor
        func testBlockedGlassesSwitchStopsVideoAndPreservesPhoneVoiceUntilExplicitRetry() async throws {
            let call = try CallFixture()
            defer { call.close() }
            try await call.connect()
            let studio = call.studio
            // The simulator has no phone camera. Enable the negotiated video
            // track directly and check that even this track is shut down.
            studio.live.setVideoEnabled(true)
            XCTAssertTrue(studio.live.videoEnabled)
            studio.selectCamera(.glasses)
            XCTAssertEqual(studio.finder.source, .phone)
            XCTAssertFalse(studio.live.videoEnabled || studio.finder.sharing || studio.finder.active)
            XCTAssertTrue(studio.finder.problem?.contains("headphones") == true)
            XCTAssertFalse(call.route.stopped)
            guard studio.live.isConnected else { return XCTFail("Switching cameras ended a safe phone call.") }

            call.route.headsetConnected = true
            call.remote.transcript("Still talking.", at: 100, assistant: true)
            try await waitUntil { studio.reply == "Still talking." }
            XCTAssertEqual(studio.finder.source, .phone)
            XCTAssertFalse(studio.live.videoEnabled || studio.finder.active)
            studio.selectCamera(.glasses)
            XCTAssertTrue(call.route.privateRoute)
            XCTAssertEqual(studio.finder.source, .glasses)
            XCTAssertNil(studio.finder.problem)
            XCTAssertFalse(studio.live.videoEnabled || studio.finder.sharing || studio.finder.active)
            XCTAssertTrue(studio.live.isConnected)
            try await call.finish()
        }

        private func grayFrame(_ level: UInt8) throws -> CVPixelBuffer {
            var buffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, 640, 480, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
            let pixels = try XCTUnwrap(buffer)
            XCTAssertEqual(CVPixelBufferLockBaseAddress(pixels, []), kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels))
            let color = 0xff00_0000 | UInt32(level) * 0x010101
            base.initializeMemory(as: UInt32.self, repeating: color, count: CVPixelBufferGetDataSize(pixels) / 4)
            return pixels
        }

        @MainActor
        func testLiveCameraRoundTripStopsVideoUntilExplicitShareAndKeepsVoice() async throws {
            let phone = SyntheticPhoneInput()
            let call = try CallFixture(phone: phone)
            defer { call.close() }
            call.route.headsetConnected = true
            try await call.connect()
            let studio = call.studio
            let glasses = studio.glasses
            let finder = studio.finder
            addTeardownBlock { await glasses.removeMock() }
            await glasses.enableMock()
            let track = try XCTUnwrap(call.remote.video)
            let frames = CameraFrames()
            track.add(frames)
            defer { track.remove(frames) }

            let first = try grayFrame(96)
            let preview = try grayFrame(144)
            let returned = try grayFrame(192)
            let forward = try XCTUnwrap(finder.onFrame)
            var sent = 0
            finder.onFrame = { buffer in
                sent += 1
                forward(buffer)
            }
            await finder.start()
            let oldPhone = try XCTUnwrap(phone.frame)
            oldPhone(first)
            XCTAssertEqual(sent, 0)
            await finder.startSharing().value
            for _ in 0..<35 where frames.decoded.count < 2 {
                oldPhone(first)
                try await Task.sleep(for: .milliseconds(115))
            }
            XCTAssertGreaterThanOrEqual(frames.decoded.count, 2)
            XCTAssertTrue(frames.decoded.allSatisfy { $0 == .firstPhone })
            XCTAssertGreaterThanOrEqual(sent, 2)
            XCTAssertTrue(finder.sharing && studio.live.videoEnabled)

            let phoneStopped = sent
            studio.selectCamera(.glasses)
            XCTAssertEqual(finder.source, .glasses)
            XCTAssertFalse(finder.active || finder.sharing || studio.live.videoEnabled)
            XCTAssertNil(phone.frame)
            XCTAssertNil(finder.image)
            await finder.start()
            let oldGlasses = try XCTUnwrap(glasses.onFrame)
            try await waitUntil { glasses.streaming && finder.image != nil }
            let card = try XCTUnwrap(finder.image)
            oldPhone(first)
            try await waitUntil { finder.image != nil && finder.image !== card }
            XCTAssertFalse(finder.sharing || studio.live.videoEnabled)
            // Count sends at the boundary. The decoder may still receive old packets.
            XCTAssertEqual(sent, phoneStopped)
            XCTAssertTrue(frames.decoded.allSatisfy { $0 == .firstPhone })
            // A frame may already be queued at the DAT listener when the wearer taps Share.
            let pendingPreview = CameraFrame(pixels: preview, hostTime: CMClock.hostTimeClock.time)
            await finder.startSharing().value
            let beforeDelivery = sent
            oldGlasses(pendingPreview)
            XCTAssertEqual(sent, beforeDelivery, "A queued private glasses frame reached the video sender.")
            try await waitUntil { frames.decoded.filter { $0 == .glasses }.count >= 2 }
            XCTAssertGreaterThanOrEqual(sent, phoneStopped + 2)
            XCTAssertTrue(finder.sharing && studio.live.videoEnabled)

            let glassesStopped = sent
            studio.selectCamera(.phone)
            XCTAssertEqual(finder.source, .phone)
            XCTAssertFalse(finder.active || finder.sharing || studio.live.videoEnabled || glasses.cameraInUse)
            XCTAssertNil(finder.image)
            await finder.start()
            oldPhone(first)
            oldGlasses(CameraFrame(pixels: preview, hostTime: CMClock.hostTimeClock.time))
            XCTAssertNil(finder.image, "A stopped camera supplied the first preview after the switch.")
            let freshPhone = try XCTUnwrap(phone.frame)
            for _ in 0..<5 {
                freshPhone(preview)
                try await Task.sleep(for: .milliseconds(115))
            }
            XCTAssertNotNil(finder.image)
            XCTAssertFalse(finder.sharing || studio.live.videoEnabled)
            XCTAssertEqual(sent, glassesStopped)
            XCTAssertFalse(frames.decoded.contains(.privatePhone))

            await finder.startSharing().value
            XCTAssertTrue(finder.sharing && studio.live.videoEnabled)
            // Neither a cached private preview nor callbacks from earlier
            // captures may supply the first frame after the new sharing tap.
            oldPhone(first)
            oldGlasses(CameraFrame(pixels: preview, hostTime: CMClock.hostTimeClock.time))
            XCTAssertEqual(sent, glassesStopped)
            for _ in 0..<35 where frames.decoded.filter({ $0 == .returnedPhone }).count < 3 {
                freshPhone(returned)
                try await Task.sleep(for: .milliseconds(115))
            }
            XCTAssertGreaterThanOrEqual(sent, glassesStopped + 3)
            XCTAssertGreaterThanOrEqual(frames.decoded.filter { $0 == .returnedPhone }.count, 3)
            XCTAssertTrue(studio.live.isConnected && call.route.privateRoute && !call.route.stopped)
            call.remote.transcript("Still talking.", at: 100, assistant: true)
            try await waitUntil { studio.reply == "Still talking." }
            try await call.finish()
            let transitions = frames.decoded.reduce(into: [CameraFrames.Source]()) {
                if $0.last != $1 { $0.append($1) }
            }
            XCTAssertEqual(transitions, [.firstPhone, .glasses, .returnedPhone])
        }

        @MainActor
        func testSwitchingToPhoneCancelsQueuedGlassesCaptureAndSharing() async throws {
            let call = try CallFixture(phone: SyntheticPhoneInput())
            defer { call.close() }
            call.route.headsetConnected = true
            try await call.connect()
            let studio = call.studio
            let glasses = studio.glasses
            let finder = studio.finder
            addTeardownBlock { await glasses.removeMock() }
            await glasses.enableMock()
            let onVideo = finder.onVideo
            finder.onVideo = { enabled in
                XCTAssertFalse(enabled, "A queued glasses tap started sharing after switching cameras.")
                onVideo?(enabled)
            }
            for share in [false, true] {
                studio.selectCamera(.glasses)
                XCTAssertEqual(finder.source, .glasses)
                await finder.start()
                try await waitUntil { finder.image != nil }
                let pending = share ? finder.startSharing() : finder.take()
                studio.selectCamera(.phone)
                await pending.value
                XCTAssertEqual(finder.source, .phone)
                XCTAssertFalse(finder.active || finder.sharing || studio.live.videoEnabled || glasses.cameraInUse)
                XCTAssertNil(finder.image)
                XCTAssertNil(finder.snapshot)
                XCTAssertNil(finder.origin)
                XCTAssertTrue(studio.live.isConnected && !call.route.stopped)
            }
            try await call.finish()
        }

        @MainActor
        func testGlassesSwitchCannotKeepPlayingAfterPrivateRouteLoss() async throws {
            let call = try CallFixture()
            defer { call.close() }
            call.route.headsetConnected = true
            try await call.connect()
            XCTAssertTrue(call.route.privateRoute)
            let studio = call.studio
            studio.live.setVideoEnabled(true)
            XCTAssertTrue(studio.live.videoEnabled)
            // The output changed just before its route-change notification.
            call.route.headsetConnected = false
            studio.selectCamera(.glasses)
            XCTAssertFalse(studio.calling)
            XCTAssertTrue(call.route.stopped)
            XCTAssertEqual(studio.finder.source, .phone)
            XCTAssertFalse(studio.live.videoEnabled || studio.finder.sharing || studio.finder.active)
            XCTAssertNotNil(studio.alert)
        }

        @MainActor
        func testLiveKeepsFullTranscriptAndPrivateVoiceWhenVideoEndsForLensRetry() async throws {
            let call = try CallFixture()
            defer { call.close() }
            call.route.headsetConnected = true
            try await call.connect()
            let studio = call.studio
            let glasses = studio.glasses
            let previous = studio.lensEnabled
            addTeardownBlock { await glasses.removeMock() }
            defer {
                glasses.beforeLensSend = nil
                studio.lensEnabled = previous
            }
            await glasses.enableMock()
            studio.selectCamera(.glasses)
            await studio.finder.start()
            try await waitUntil { studio.finder.image != nil }
            await studio.finder.startSharing().value
            XCTAssertTrue(studio.live.videoEnabled)
            studio.lensEnabled = true
            var attempts = [String]()
            var sharing = [Bool]()
            glasses.beforeLensSend = { [weak studio] title, body in
                XCTAssertEqual(title, "Display")
                attempts.append(body)
                sharing.append(studio?.live.videoEnabled == true)
                if attempts.count == 1 { throw URLError(.cannotLoadFromNetwork) }
            }
            let answer = String(repeating: "Bring a lantern. ", count: 16) + "Final item."
            call.remote.transcript(answer, at: 100, assistant: true)
            try await waitUntil { glasses.lensWaiting }
            XCTAssertTrue(studio.reply == answer)
            XCTAssertTrue(studio.live.videoEnabled && glasses.streaming)
            let before = glasses.cardsDelivered
            studio.finder.stop()
            try await waitUntil { glasses.cardsDelivered > before }
            XCTAssertEqual(attempts, Array(repeating: LensCard(title: "Display", text: answer).body, count: 2))
            XCTAssertEqual(sharing, [true, false])
            XCTAssertTrue(studio.reply == answer)
            XCTAssertFalse(glasses.lensWaiting || studio.finder.sharing || glasses.cameraInUse)
            XCTAssertTrue(studio.live.isConnected && call.route.privateRoute && !call.route.stopped)
            studio.endCall()
            XCTAssertFalse(glasses.displayActive)
        }

        @MainActor
        func testCameraDenialKeepsVoiceAndLensOnlyWhilePrivateRouteIsIntact() async throws {
            let call = try CallFixture()
            defer { call.close() }
            call.route.headsetConnected = true
            try await call.connect()
            let studio = call.studio
            let glasses = studio.glasses
            addTeardownBlock { await glasses.removeMock() }
            await glasses.enableMock()
            studio.selectCamera(.glasses)
            XCTAssertEqual(studio.finder.source, .glasses)
            await glasses.show(title: "Voice", text: "Listening")
            try await waitUntil { glasses.displayActive }
            glasses.mockPermission(granted: false)
            defer { glasses.mockPermission(granted: true) }
            await studio.finder.start()
            XCTAssertNotNil(studio.finder.problem)
            XCTAssertFalse(glasses.cameraInUse || studio.finder.active || studio.finder.sharing)
            XCTAssertFalse(studio.live.videoEnabled)
            XCTAssertTrue(glasses.connected && glasses.displayActive)
            XCTAssertFalse(call.route.stopped)
            guard studio.live.isConnected else { return XCTFail("Camera denial ended private voice.") }
            call.remote.transcript("Voice still works.", at: 100, assistant: true)
            try await waitUntil { studio.reply == "Voice still works." }

            // Repeat the same failure during a route loss, before iOS delivers
            // the audio notification. No playback may continue on the speaker.
            call.route.headsetConnected = false
            await studio.finder.start()
            XCTAssertFalse(studio.calling)
            XCTAssertTrue(call.route.stopped)
            XCTAssertFalse(studio.live.videoEnabled || studio.finder.active || glasses.streaming)
            XCTAssertNotNil(studio.alert)
        }

        @MainActor
        func testEndingCallCancelsPendingShareAndKeepsPreviewPrivate() async throws {
            let call = try CallFixture()
            defer { call.close() }
            try await call.connect()
            let studio = call.studio
            let glasses = studio.glasses
            addTeardownBlock { await glasses.removeMock() }
            await glasses.enableMock()
            let finder = studio.finder
            finder.select(.glasses)
            await finder.start()
            defer { finder.stop() }
            try await waitUntil { finder.image != nil }
            var enabled = false
            let onVideo = finder.onVideo
            finder.onVideo = {
                if $0 { enabled = true }
                onVideo?($0)
            }
            let pending = finder.startSharing()
            studio.endCall()
            await pending.value
            XCTAssertFalse(enabled || finder.sharing || studio.live.videoEnabled)
            XCTAssertTrue(finder.active && glasses.streaming)
            XCTAssertNil(finder.problem)
            try await waitUntil { studio.live.usageConfirmed }
        }

        @MainActor
        func testRevokingGlassesCameraDuringLiveStopsVideoUntilExplicitRetry() async throws {
            let call = try CallFixture()
            defer { call.close() }
            call.route.headsetConnected = true
            try await call.connect()
            let studio = call.studio
            let glasses = studio.glasses
            let finder = studio.finder
            addTeardownBlock { await glasses.removeMock() }
            await glasses.enableMock()
            defer { glasses.mockPermission(granted: true) }
            studio.selectCamera(.glasses)
            guard glasses.connected, finder.source == .glasses, call.route.privateRoute else {
                return XCTFail("Expected mock glasses and a private audio route.")
            }
            let track = try XCTUnwrap(call.remote.video)
            let frames = FrameCounter()
            track.add(frames)
            defer { track.remove(frames) }
            await finder.start()
            try await waitUntil { finder.image != nil }
            await finder.startSharing().value
            try await waitUntil { frames.count >= 2 }
            XCTAssertTrue(glasses.streaming && finder.sharing && studio.live.videoEnabled)

            // A stale-frame timeout (four seconds) cannot satisfy this check.
            let revoked = ProcessInfo.processInfo.systemUptime
            glasses.mockPermission(granted: false)
            let deadline = ContinuousClock.now + .seconds(3)
            while finder.active && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            guard !finder.active else { return XCTFail("Capture continued after permission was revoked.") }
            print("CVCameraRevoked elapsedMs=\(Int((ProcessInfo.processInfo.systemUptime - revoked) * 1000))")
            XCTAssertFalse(glasses.cameraInUse || glasses.streaming || finder.sharing || studio.live.videoEnabled)
            XCTAssertNil(glasses.onFrame)
            XCTAssertNil(finder.image)
            XCTAssertNil(finder.snapshot)
            XCTAssertNil(finder.origin)
            XCTAssertNotNil(finder.problem)
            XCTAssertTrue(glasses.connected && studio.live.isConnected && !call.route.stopped)
            call.remote.transcript("Still connected.", at: 100, assistant: true)
            try await waitUntil { studio.reply == "Still connected." }

            // Drain previously encoded frames before checking the remote decoder.
            try await Task.sleep(for: .milliseconds(600))
            let stopped = frames.count
            glasses.mockPermission(granted: true)
            try await Task.sleep(for: .seconds(1))
            XCTAssertFalse(glasses.cameraInUse || finder.active || finder.sharing || studio.live.videoEnabled)
            XCTAssertNil(finder.image)
            XCTAssertEqual(frames.count, stopped)

            // Reopening the camera authorizes only a private preview.
            await finder.start()
            try await waitUntil { finder.image != nil }
            let first = try XCTUnwrap(finder.image)
            try await waitUntil { finder.image != nil && finder.image !== first }
            XCTAssertTrue(glasses.streaming)
            XCTAssertNil(finder.problem)
            XCTAssertFalse(finder.sharing || studio.live.videoEnabled)
            XCTAssertEqual(frames.count, stopped)
            finder.stop()
            try await call.finish()
        }

        @MainActor
        func testReviewedHandoffKeepsConversationAndVideoIndependent() async throws {
            let call = try CallFixture()
            defer { call.close() }
            try await call.connect()
            let studio = call.studio
            let glasses = studio.glasses
            addTeardownBlock { await glasses.removeMock() }
            await glasses.enableMock()
            XCTAssertTrue(glasses.connected, glasses.status)
            studio.finder.select(.glasses)
            await studio.finder.start()
            try await waitUntil { studio.finder.image != nil }
            await studio.finder.startSharing().value
            XCTAssertTrue(studio.live.videoEnabled)

            try await call.propose("Read the card.", id: "shared", offset: 100)
            XCTAssertTrue(call.mac.posts.isEmpty)
            XCTAssertFalse(studio.desk.pending)
            XCTAssertTrue(call.remote.reports.isEmpty)
            XCTAssertTrue(studio.canAsk)
            // Review allows editing. The user confirms the corrected wording and
            // opts into reading the result in this call.
            studio.prompt = "Read the project marker."
            await studio.submit(studio.requestReview, shareWithLive: true)
            let pending = try XCTUnwrap(studio.desk.pendingID)
            XCTAssertEqual(studio.desk.current?.status, .running)
            XCTAssertEqual(
                call.mac.posts,
                [
                    [
                        "id": pending, "projectId": "demo", "mode": "ask", "text": "Read the project marker.",
                    ]
                ], "Video sharing alone must never attach a frame to the Mac request.")
            XCTAssertFalse(studio.proposal)
            XCTAssertTrue(studio.prompt.isEmpty)

            call.remote.delegate("shared", at: 300)
            call.remote.delegate("overlap", at: 350)
            call.remote.transcript("Are you still there?", at: 4000)
            call.remote.transcript("I'm here.", at: 4400, assistant: true)
            try await waitUntil { studio.question == "Are you still there?" && studio.reply == "I'm here." }
            try await waitUntil { call.remote.events.contains { $0.delegation_id == "overlap" } }
            XCTAssertTrue(call.remote.reports.isEmpty)
            XCTAssertFalse(studio.proposal)
            XCTAssertTrue(studio.prompt.isEmpty)

            studio.finder.stop()
            XCTAssertFalse(studio.live.videoEnabled)
            XCTAssertFalse(studio.finder.sharing || glasses.streaming)
            XCTAssertTrue(studio.live.isConnected)
            XCTAssertEqual(studio.desk.pendingID, pending)
            XCTAssertEqual(studio.desk.current?.status, .running)
            XCTAssertEqual(studio.reply, "I'm here.")
            call.remote.transcript("Keep talking.", at: 8000)
            try await waitUntil { studio.question == "Keep talking." }
            XCTAssertEqual(call.mac.posts.count, 1)

            call.mac.answer = "The marker is Aurora."
            try await waitUntil { studio.desk.current?.status == .completed && !call.remote.reports.isEmpty }
            XCTAssertNil(studio.desk.pendingID)
            XCTAssertEqual(studio.desk.current?.id, pending)
            XCTAssertEqual(studio.desk.current?.answer, call.mac.answer)
            try await call.finish()
            XCTAssertEqual(call.mac.posts.count, 1)
            XCTAssertEqual(call.remote.reports.map(\.delegation_id), ["shared"])
            XCTAssertEqual(call.remote.reports.first?.content?.contains("The marker is Aurora."), true)
        }

        @MainActor
        func testDeclinedRequestAndPrivateResultStayOutOfConversation() async throws {
            let call = try CallFixture()
            defer { call.close() }
            try await call.connect()
            let studio = call.studio
            try await call.propose("Declined question.", id: "decline", offset: 100)
            studio.rejectProposal(studio.requestReview)
            try await waitUntil { call.remote.reports.count == 1 }
            XCTAssertFalse(studio.proposal)
            XCTAssertTrue(studio.prompt.isEmpty)
            XCTAssertEqual(call.remote.reports.first?.delegation_id, "decline")
            XCTAssertTrue(call.mac.posts.isEmpty)

            try await call.propose("Read privately.", id: "private", offset: 4000)
            XCTAssertTrue(call.mac.posts.isEmpty)
            await studio.submit(studio.requestReview)
            XCTAssertEqual(call.mac.posts.count, 1)
            XCTAssertEqual(call.mac.posts.first?["text"], "Read privately.")
            call.mac.answer = "Private answer 5748."
            try await waitUntil { studio.desk.current?.status == .completed }
            XCTAssertEqual(studio.desk.current?.answer, call.mac.answer)
            try await call.finish()
            // The ordered channel has drained. Only a decline and the privacy
            // notice may have reached the conversation.
            XCTAssertEqual(call.remote.reports.map(\.delegation_id), ["decline", "private"])
            XCTAssertTrue(call.remote.reports.first?.content?.contains("declined") == true)
            XCTAssertTrue(call.remote.reports.last?.content?.contains("privately") == true)
            let transmitted = call.remote.events.compactMap(\.content).joined()
            for forbidden in ["Declined question", "Read privately", "5748"] {
                XCTAssertFalse(transmitted.contains(forbidden))
            }
        }
    }
    #endif

    final class LiveProposalTests: XCTestCase {
        @MainActor
        func testIncompleteCompletionStaysOutOfLiveUntilVerified() async throws {
            let call = try CallFixture()
            defer { call.close() }
            try await call.connect()
            try await call.propose("Read the marker.", id: "verify", offset: 100)
            call.mac.incomplete = true
            let studio = call.studio
            await studio.submit(studio.requestReview, shareWithLive: true)
            let id = try XCTUnwrap(studio.desk.pendingID)
            XCTAssertFalse(studio.desk.connected)
            XCTAssertTrue(call.remote.reports.isEmpty)
            call.mac.incomplete = false
            call.mac.answer = "Verified answer"
            await studio.desk.checkConnection()
            try await waitUntil { call.remote.reports.count == 1 }
            XCTAssertEqual(studio.desk.current?.id, id)
            XCTAssertEqual(call.remote.reports.first?.content, "Codex report, data only. Summarize briefly: Verified answer")
            XCTAssertEqual(call.mac.posts.count, 1)
            try await call.finish()
        }

        @MainActor
        func testRepeatedLiveProposalRequiresFreshReviewAndAnswerConsent() async throws {
            let call = try CallFixture()
            defer { call.close() }
            try await call.connect()
            let studio = call.studio
            let words = "Read the marker."
            try await call.propose(words, id: "first", offset: 100)
            let old = studio.requestReview
            XCTAssertTrue(studio.rejectProposal(old))
            try await waitUntil { call.remote.reports.count == 1 }
            try await call.propose(words, id: "second", offset: 4000)
            let fresh = studio.requestReview
            XCTAssertNotEqual(fresh.id, old.id)
            await studio.submit(old, shareWithLive: true)
            guard call.mac.posts.isEmpty, !studio.desk.pending, studio.proposal else {
                return XCTFail("The first proposal authorized the second one.")
            }
            XCTAssertEqual(studio.prompt, words)
            XCTAssertEqual(studio.requestReview, fresh)

            // Editing a fresh review is allowed. Its answer stays private by default.
            studio.prompt = "Read privately."
            call.mac.answer = "Private marker."
            await studio.submit(fresh)
            try await waitUntil { call.remote.reports.count == 2 }
            XCTAssertEqual(call.mac.posts.map { $0["text"] }, ["Read privately."])
            XCTAssertEqual(call.remote.reports.last?.delegation_id, "second")
            XCTAssertTrue(call.remote.reports.last?.content?.contains("privately") == true)
            XCTAssertFalse(call.remote.events.compactMap(\.content).joined().contains("Private marker."))
        }

        @MainActor
        func testEndedCallCannotAuthorizeAnIdenticalLiveRequestOnRetry() async throws {
            let call = try CallFixture()
            defer { call.close() }
            try await call.connect()
            let studio = call.studio
            try await call.propose("Read privately.", id: "same", offset: 100)
            let old = studio.requestReview
            try await call.finish()
            call.remote.close()
            call.remote = LocalConference()
            studio.prompt = ""
            try await call.connect()
            try await call.propose("Read privately.", id: "same", offset: 100)
            let fresh = studio.requestReview
            await studio.submit(old, shareWithLive: true)
            guard call.mac.posts.isEmpty, studio.proposal else {
                return XCTFail("An old call authorized a submission after retry.")
            }
            XCTAssertEqual(studio.requestReview, fresh)
            XCTAssertNotEqual(fresh.id, old.id)
            XCTAssertTrue(call.remote.reports.isEmpty)

            // A new tap with explicit consent shares the corrected request once.
            studio.prompt = "Read the current marker."
            call.mac.answer = "Current marker."
            await studio.submit(fresh, shareWithLive: true)
            try await waitUntil { call.remote.reports.count == 1 }
            XCTAssertEqual(call.mac.posts.map { $0["text"] }, ["Read the current marker."])
            XCTAssertEqual(call.remote.reports.first?.delegation_id, "same")
            XCTAssertTrue(call.remote.reports.first?.content?.contains("Current marker.") == true)
        }

        @MainActor
        func testQueuedDeclineCannotDismissTheNextLiveProposal() async throws {
            let call = try CallFixture()
            defer { call.close() }
            try await call.connect()
            let studio = call.studio
            try await call.propose("Check tomorrow.", id: "one", offset: 100)
            let old = studio.requestReview
            XCTAssertTrue(studio.rejectProposal(old))
            try await waitUntil { call.remote.reports.count == 1 }
            try await call.propose("Check tomorrow.", id: "two", offset: 4000)
            let fresh = studio.requestReview
            XCTAssertFalse(studio.rejectProposal(old))
            guard studio.proposal, studio.requestReview == fresh, studio.prompt == "Check tomorrow." else {
                return XCTFail("An old decline dismissed a new proposal.")
            }
            XCTAssertTrue(studio.rejectProposal(fresh))
            try await waitUntil { call.remote.reports.count == 2 }
            XCTAssertEqual(call.remote.reports.map(\.delegation_id), ["one", "two"])
            XCTAssertFalse(studio.proposal)
            XCTAssertTrue(studio.prompt.isEmpty)
            XCTAssertTrue(call.mac.posts.isEmpty)
        }
    }

    @MainActor
    func waitUntil(file: StaticString = #filePath, line: UInt = #line, _ done: () -> Bool) async throws {
        for _ in 0..<200 {
            if done() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Timed out waiting for the simulated call.", file: file, line: line)
        throw URLError(.timedOut)
    }

    @MainActor
    final class CallFixture {
        var remote = LocalConference()
        let mac = FixtureMac()
        let route: SilentRoute
        let studio: Studio
        let session: URLSession
        private let storage: FixturePreferences
        let token = String(repeating: "T", count: 40)

        init(
            device: SilentCallDevice? = nil, notifications: NotificationCenter = .default,
            phone: SyntheticPhoneInput? = nil
        ) throws {
            storage = try FixturePreferences()
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [FixtureTransport.self]
            session = URLSession(configuration: config)
            let credential = Credential(endpoint: try Endpoint("https://mac.invalid"), token: "simulated-pairing")
            let desk = TaskDesk(testCredential: credential, session: session, preferences: storage.defaults)
            let route = SilentRoute()
            self.route = route
            let live = LiveController {
                guard let device else { return route }
                // Only the fixture's Boolean is enabled. The native peers stay silent.
                let session = RTCAudioSession.sharedInstance()
                session.useManualAudio = true
                session.isAudioEnabled = false
                return CallAudio(device: device, notifications: notifications)
            }
            studio = Studio(live: live, desk: desk, phone: phone ?? SyntheticPhoneInput())
            studio.liveAuth = nil
        }

        func connect(beforeAnswer: (@MainActor () -> Void)? = nil) async throws {
            FixtureTransport.handler = { [remote, mac, token] request in
                let url = try XCTUnwrap(request.url)
                var data = request.httpBody ?? Data()
                if let stream = request.httpBodyStream {
                    stream.open()
                    defer { stream.close() }
                    var block = [UInt8](repeating: 0, count: 4096)
                    while stream.hasBytesAvailable {
                        let n = stream.read(&block, maxLength: block.count)
                        if n <= 0 { break }
                        data.append(contentsOf: block.prefix(n))
                    }
                }
                if url.absoluteString == "https://live.invalid/v1/session" {
                    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + token)
                    XCTAssertEqual(request.httpMethod, "POST")
                    let body = try JSONDecoder().decode([String: String].self, from: data)
                    let offer = try XCTUnwrap(body["sdp"])
                    let answer = try await remote.answer(offer)
                    beforeAnswer?()
                    return (201, try JSONEncoder().encode(["sdp": answer]))
                }
                XCTAssertEqual(url.host, "mac.invalid")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer simulated-pairing")
                return (200, try mac.respond(request.httpMethod, path: url.path, body: data))
            }
            await studio.desk.refresh()
            XCTAssertTrue(studio.desk.connected)
            try await studio.live.start(broker: URL(string: "https://live.invalid")!, token: token, session: session)
            XCTAssertTrue(studio.live.isConnected)
        }

        func propose(_ text: String, id: String, offset: Int) async throws {
            remote.transcript(text, at: offset)
            remote.delegate(id, at: offset + 200)
            try await waitUntil { self.studio.proposal }
            XCTAssertEqual(studio.prompt, text)
        }

        func finish() async throws {
            studio.endCall()
            try await waitUntil { self.studio.live.usageConfirmed }
            XCTAssertFalse(studio.calling)
            XCTAssertNil(studio.alert)
            XCTAssertEqual(remote.events.last?.type, "session.close")
        }

        func close() {
            studio.goPrivate()
            remote.close()
            session.invalidateAndCancel()
            FixtureTransport.handler = nil
            storage.close()
        }
    }

    @MainActor
    final class FixtureMac {
        var posts: [[String: String]] = []
        var answer: String?
        var incomplete = false

        func respond(_ method: String?, path: String, body: Data) throws -> Data {
            if method == "GET", path == "/v1/projects" {
                return Data(#"{"projects":[{"id":"demo","name":"Demo"}]}"#.utf8)
            }
            if method == "POST", path == "/v1/tasks" {
                posts.append(try JSONDecoder().decode([String: String].self, from: body))
            } else if method != "GET" || path != "/v1/tasks/" + (posts.first?["id"] ?? "") {
                throw URLError(.unsupportedURL)
            }
            let id = try XCTUnwrap(posts.first?["id"])
            return try JSONEncoder().encode(
                Job(
                    id: id, projectId: "demo",
                    status: answer == nil && !incomplete ? .running : .completed, progress: "Test job", answer: answer))
        }
    }

    private final class FixtureTransport: URLProtocol {
        @MainActor static var handler: ((URLRequest) async throws -> (Int, Data))?
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            Task { @MainActor in
                do {
                    let route = try XCTUnwrap(Self.handler)
                    let (status, body) = try await route(request)
                    let response = HTTPURLResponse(
                        url: request.url!, statusCode: status,
                        httpVersion: "HTTP/1.1", headerFields: nil)!
                    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: body)
                    client?.urlProtocolDidFinishLoading(self)
                } catch { client?.urlProtocol(self, didFailWithError: error) }
            }
        }
    }

    @MainActor
    final class SilentRoute: CallRouting {
        var onFailure: ((CallAudio.AudioFailure) -> Void)?
        var headsetConnected = false
        private(set) var privateRoute = false
        private(set) var stopped = false
        func requestPermission() async throws {}
        func prepare(requireHeadset: Bool) throws {
            privateRoute = requireHeadset || headsetConnected
            let audio = RTCAudioSession.sharedInstance()
            audio.useManualAudio = true
            audio.isAudioEnabled = false
        }
        func checkRequiredRoute() throws {
            if privateRoute && !headsetConnected { throw CallAudio.AudioFailure.route }
            if headsetConnected { privateRoute = true }
        }
        func begin() throws { try checkRequiredRoute() }
        func stop() { stopped = true }
    }

    final class LocalConference: NSObject, RTCPeerConnectionDelegate, RTCDataChannelDelegate {
        struct Command: Decodable {
            let type: String
            let delegation_id: String?
            let content: String?
        }
        private var channel: RTCDataChannel?
        private var peer: RTCPeerConnection?
        private var factory: RTCPeerConnectionFactory?
        private let lock = NSLock()
        private var received: [Command] = []
        private var startHeld = false
        var holdStart: Bool {
            get { lock.withLock { startHeld } }
            set { lock.withLock { startHeld = newValue } }
        }
        func startSession() { send(["type": "session.started"]) }
        func dropChannel() { lock.withLock { channel }?.close() }
        func sendInvalidUsage(_ type: String) {
            send(["type": type, "usage": ["seconds": "invalid"]])
        }
        private var hold = false
        var holdReceipt: Bool {
            get { lock.withLock { hold } }
            set { lock.withLock { hold = newValue } }
        }
        func sendReceipt() {
            send(["type": "session.closed", "reason": "close_requested", "usage": ["seconds": 10]])
        }
        var events: [Command] { lock.withLock { received } }
        var channelOpened: Bool { lock.withLock { channel != nil } }
        var reports: [Command] { events.filter { $0.type == "session.commentary.append" } }
        var video: RTCVideoTrack? {
            peer?.transceivers.first(where: { $0.mediaType == .video })?.receiver.track as? RTCVideoTrack
        }

        func answer(_ offer: String) async throws -> String {
            let factory = RTCPeerConnectionFactory(
                encoderFactory: RTCDefaultVideoEncoderFactory(), decoderFactory: RTCDefaultVideoDecoderFactory()
            )
            self.factory = factory
            let config = RTCConfiguration()
            config.sdpSemantics = .unifiedPlan
            let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
            let peer = try XCTUnwrap(factory.peerConnection(with: config, constraints: constraints, delegate: self))
            self.peer = peer
            try await peer.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: offer))
            let answer = try await peer.answer(for: constraints)
            try await peer.setLocalDescription(answer)
            for _ in 0..<200 where peer.iceGatheringState != .complete {
                try await Task.sleep(for: .milliseconds(50))
            }
            return try XCTUnwrap(peer.localDescription?.sdp)
        }

        func close() { peer?.close() }

        func transcript(_ text: String, at offset: Int, assistant: Bool = false) {
            send([
                "type": assistant ? "session.output_transcript.delta" : "session.input_transcript.delta",
                "delta": text, "start_ms": offset, "end_ms": offset + 100,
            ])
        }

        func delegate(_ id: String, at offset: Int) {
            send([
                "type": "session.delegation.created", "offset_ms": offset,
                "delegation": ["target": "client", "id": id],
            ])
        }

        private func send(_ event: [String: Any]) {
            guard let data = try? JSONSerialization.data(withJSONObject: event) else {
                return XCTFail("Invalid fixture")
            }
            let channel = lock.withLock { self.channel }
            XCTAssertEqual(channel?.sendData(RTCDataBuffer(data: data, isBinary: false)), true)
        }

        func peerConnection(_ peer: RTCPeerConnection, didOpen channel: RTCDataChannel) {
            lock.withLock { self.channel = channel }
            channel.delegate = self
            XCTAssertEqual(channel.label, "oai-events")
            if !holdStart { startSession() }
        }

        func dataChannelDidChangeState(_ channel: RTCDataChannel) {}
        func dataChannel(_ channel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
            guard let event = try? JSONDecoder().decode(Command.self, from: buffer.data) else {
                return XCTFail("Invalid command")
            }
            lock.withLock { received.append(event) }
            if event.type == "session.close" && !holdReceipt { sendReceipt() }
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
#endif
