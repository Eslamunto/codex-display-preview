#if DEBUG && targetEnvironment(simulator)
    import XCTest
    @testable import CodexDisplay

    final class LensDeliveryTests: XCTestCase {
        @MainActor
        private func capture(open: Bool = true) async throws -> Studio {
            let studio = Studio(speech: Speech(io: SilentSpeechIO()))
            let glasses = studio.glasses
            let optIn = studio.lensEnabled
            addTeardownBlock { @MainActor in
                glasses.beforeLensSend = nil
                studio.goPrivate()
                studio.lensEnabled = optIn
                await glasses.removeMock()
            }
            await glasses.enableMock()
            studio.lensEnabled = true
            studio.selectCamera(.glasses)
            if open {
                await studio.finder.start()
                try await waitUntil { glasses.streaming }
            }
            return studio
        }

        @MainActor
        func testCameraStartingMidSendDefersUntilRelease() async throws {
            try await checkLateCapture(closeDuringSend: false)
        }

        @MainActor
        func testCaptureEntirelyWithinSendRetriesAfterLateFailure() async throws {
            try await checkLateCapture(closeDuringSend: true)
        }

        @MainActor
        private func checkLateCapture(closeDuringSend: Bool) async throws {
            let studio = try await capture(open: false)
            let glasses = studio.glasses
            var attempts = 0
            glasses.beforeLensSend = { [weak studio] _, _ in
                attempts += 1
                if attempts == 1, let studio {
                    await studio.finder.start()
                    try await waitUntil { studio.glasses.streaming }
                    if closeDuringSend { studio.finder.stop() }
                    throw URLError(.timedOut)
                }
            }
            await glasses.show(title: "Codex", text: "Bring tea")
            if !closeDuringSend {
                XCTAssertTrue(glasses.lensWaiting && glasses.streaming)
                studio.finder.stop()
            }
            try await waitUntil { !glasses.lensInUse || glasses.cardsDelivered == 1 }
            XCTAssertEqual(attempts, 2)
            XCTAssertEqual(glasses.cardsDelivered, 1)
        }

        @MainActor
        func testFailedSendAfterClosingCameraRetriesOnce() async throws {
            let studio = try await capture()
            let glasses = studio.glasses
            var attempts = [Bool]()
            glasses.beforeLensSend = { [weak glasses] _, _ in
                attempts.append(glasses?.streaming == true)
                if attempts.count == 1 {
                    glasses?.stopCamera()
                    throw URLError(.timedOut)
                }
            }
            await glasses.show(title: "Codex", text: "Bring tea")
            try await waitUntil { !glasses.lensInUse || glasses.cardsDelivered == 1 }
            XCTAssertEqual(attempts, [true, false], glasses.status)
            XCTAssertEqual(glasses.cardsDelivered, 1)
        }

        @MainActor
        func testPendingCardCannotBeatANewerLiveCaption() async throws {
            let studio = try await capture()
            let glasses = studio.glasses
            var attempts = [String]()
            glasses.beforeLensSend = { _, body in
                attempts.append(body)
                if attempts.count == 1 { throw URLError(.timedOut) }
            }
            await glasses.show(title: "Codex", text: "Old")
            XCTAssertTrue(glasses.lensWaiting)
            studio.live.onReply?("New")
            XCTAssertFalse(glasses.lensWaiting)
            studio.finder.stop()
            try await waitUntil { attempts.last == "New" }
            XCTAssertEqual(attempts, ["Old", "New"])
        }

        @MainActor
        func testRevokedCameraDoesNotFlushWaitingCard() async throws {
            let studio = try await capture()
            let glasses = studio.glasses
            defer { glasses.mockPermission(granted: true) }
            var attempts = 0
            glasses.beforeLensSend = { _, _ in
                attempts += 1
                if attempts == 1 { throw URLError(.timedOut) }
            }
            await glasses.show(title: "Display", text: "Private fixture")
            XCTAssertTrue(glasses.lensWaiting)
            glasses.mockPermission(granted: false)
            _ = await glasses.recheckCameraPermission()
            try await waitUntil { !glasses.cameraInUse }
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertFalse(glasses.lensWaiting || glasses.displayActive)
            XCTAssertEqual(attempts, 1)
        }

        @MainActor
        func testRetryFailureStopsAtPhoneAndReleasesThePanel() async throws {
            let studio = try await capture()
            let glasses = studio.glasses
            var attempts = 0
            glasses.beforeLensSend = { _, _ in
                attempts += 1
                throw URLError(.timedOut)
            }
            await glasses.show(title: "Codex", text: "Read me")
            XCTAssertTrue(glasses.lensWaiting)
            studio.finder.stop()
            try await waitUntil { attempts >= 2 && !glasses.lensInUse }
            XCTAssertEqual(attempts, 2)
            XCTAssertEqual(glasses.cardsDelivered, 0)
            XCTAssertTrue(glasses.status.contains("iPhone"))
            glasses.beforeLensSend = nil
            await glasses.show(title: "Codex", text: "New answer")
            XCTAssertEqual(glasses.cardsDelivered, 1)
        }

        @MainActor
        func testNewCameraCancelsRetryBeforeItStarts() async throws {
            let studio = try await capture()
            let glasses = studio.glasses
            var attempts = 0
            glasses.beforeLensSend = { _, _ in
                attempts += 1
                throw URLError(.timedOut)
            }
            await glasses.show(title: "Codex", text: "Read me")
            XCTAssertTrue(glasses.lensWaiting)
            studio.finder.stop()
            await studio.finder.start()
            try await waitUntil { glasses.streaming }
            XCTAssertFalse(glasses.lensInUse)
            XCTAssertEqual(attempts, 1)
        }

        @MainActor
        func testDismissAndOptOutBothDiscardPendingCards() async throws {
            let studio = try await capture()
            let glasses = studio.glasses
            var attempts = [String]()
            glasses.beforeLensSend = { _, body in
                attempts.append(body)
                if attempts.count < 3 { throw URLError(.timedOut) }
            }
            await glasses.show(title: "Codex", text: "Dismiss")
            XCTAssertTrue(glasses.lensWaiting)
            studio.clearLens()
            XCTAssertFalse(glasses.lensInUse)
            XCTAssertFalse(glasses.status.contains("Stop the camera"))
            await glasses.show(title: "Codex", text: "Opt out")
            XCTAssertTrue(glasses.lensWaiting)
            studio.lensEnabled = false
            studio.lensEnabled = true
            XCTAssertFalse(glasses.lensInUse)
            studio.finder.stop()
            await glasses.show(title: "Codex", text: "Latest")
            XCTAssertEqual(attempts, ["Dismiss", "Opt out", "Latest"])
            XCTAssertEqual(glasses.cardsDelivered, 1)
        }

        @MainActor
        func testDisconnectAndReconnectCannotRestoreWaitingReply() async throws {
            let studio = try await capture()
            let glasses = studio.glasses
            var attempts = [String]()
            glasses.beforeLensSend = { _, body in
                attempts.append(body)
                if attempts.count == 1 { throw URLError(.timedOut) }
            }
            await glasses.show(title: "Codex", text: "Old")
            XCTAssertTrue(glasses.lensWaiting)
            glasses.mockPower(false)
            try await waitUntil { !glasses.connected && !studio.finder.active }
            glasses.mockPower(true)
            try await waitUntil { glasses.connected }
            XCTAssertFalse(glasses.lensInUse)
            await glasses.show(title: "Codex", text: "New")
            XCTAssertEqual(attempts, ["Old", "New"])
            XCTAssertEqual(glasses.cardsDelivered, 1)
        }

        @MainActor
        func testDismissDuringRetryCannotAcknowledgeTheOldCard() async throws {
            let studio = try await capture()
            let glasses = studio.glasses
            var attempts = 0
            glasses.beforeLensSend = { [weak studio] _, _ in
                attempts += 1
                if attempts == 1 { throw URLError(.timedOut) }
                studio?.clearLens()
            }
            await glasses.show(title: "Codex", text: "Old")
            XCTAssertTrue(glasses.lensWaiting)
            studio.finder.stop()
            try await waitUntil { attempts == 2 }
            XCTAssertFalse(glasses.lensInUse)
            XCTAssertEqual(glasses.cardsDelivered, 0)
        }
    }
#endif
