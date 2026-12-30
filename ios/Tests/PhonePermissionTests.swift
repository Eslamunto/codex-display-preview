#if DEBUG
    import CoreMedia
    import CoreVideo
    import UIKit
    import XCTest
    @testable import CodexDisplay

    /// Delivers only generated pixels. Retaining a callback in a test simulates
    /// work that was already queued when the old camera input stopped.
    @MainActor
    final class SyntheticPhoneInput: PhoneVideoInput {
        var authorized = true
        private(set) var requests = 0
        private(set) var starts = 0
        private(set) var receive: (@MainActor (CameraFrame) -> Void)?
        var frame: (@MainActor (CVPixelBuffer) -> Void)? {
            guard let receive else { return nil }
            return { receive(CameraFrame(pixels: $0, hostTime: CMClock.hostTimeClock.time)) }
        }
        private(set) var report: (@MainActor (String) -> Void)?

        func queued(_ pixels: CVPixelBuffer) throws -> @MainActor () -> Void {
            let deliver = try XCTUnwrap(receive)
            let sample = CameraFrame(pixels: pixels, hostTime: CMClock.hostTimeClock.time)
            return { deliver(sample) }
        }

        func requestAccess() async -> Bool {
            requests += 1
            return authorized
        }

        func start(
            frame: @escaping @MainActor (CameraFrame) -> Void,
            report: @escaping @MainActor (String) -> Void
        ) {
            starts += 1
            receive = frame
            self.report = report
        }

        func stop() {
            receive = nil
            report = nil
        }
    }

    final class PhonePermissionTests: XCTestCase {
        @MainActor
        private func preview(log: FieldLog? = nil) async throws -> (Viewfinder, SyntheticPhoneInput, CVPixelBuffer) {
            var buffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
            let pixels = try XCTUnwrap(buffer)
            XCTAssertEqual(CVPixelBufferLockBaseAddress(pixels, []), kCVReturnSuccess)
            do {
                defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
                let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels))
                base.initializeMemory(as: UInt8.self, repeating: 255, count: CVPixelBufferGetDataSize(pixels))
            }
            let phone = SyntheticPhoneInput()
            let finder = Viewfinder(glasses: GlassesController(), phone: phone)
            finder.onEvent = { log?.record($0) }
            await finder.start()
            let deliver = try XCTUnwrap(phone.frame)
            deliver(pixels)
            XCTAssertTrue(finder.active)
            XCTAssertNotNil(finder.image)
            XCTAssertFalse(finder.sharing)
            return (finder, phone, pixels)
        }

        @MainActor
        private func assertStopped(_ finder: Viewfinder, _ phone: SyntheticPhoneInput) {
            XCTAssertFalse(finder.active || finder.sharing)
            XCTAssertNil(phone.frame)
            XCTAssertNil(phone.report)
            XCTAssertNil(finder.image)
            XCTAssertNil(finder.snapshot)
            XCTAssertNil(finder.origin)
            XCTAssertNotNil(finder.problem)
        }

        @MainActor
        func testPhoneSamplesRequireVerifiableCaptureTimeForVideo() async throws {
            let (finder, phone, pixels) = try await preview()
            defer { finder.stop() }
            let receive = try XCTUnwrap(phone.receive)
            let clock = CMClock.hostTimeClock
            let early = clock.time
            var frames = 0
            finder.onFrame = { _ in frames += 1 }
            await finder.startSharing().value

            // A camera output delegate itself can be late, before the main actor hop.
            let now = clock.time
            let buffered = CameraFrame.phoneTime(early, clock: clock, received: now)
            XCTAssertEqual(buffered, early)
            receive(CameraFrame(pixels: pixels, hostTime: buffered))
            XCTAssertEqual(frames, 0)
            XCTAssertTrue(finder.sharing)
            let current = CameraFrame.phoneTime(now, clock: clock, received: clock.time)
            receive(CameraFrame(pixels: pixels, hostTime: current))
            XCTAssertEqual(frames, 1)

            XCTAssertFalse(CameraFrame.phoneTime(now, clock: nil, received: now).isValid)
            XCTAssertFalse(CameraFrame.phoneTime(now, clock: clock, received: early).isValid)
            let missing = CameraFrame.phoneTime(.indefinite, clock: clock, received: now)
            XCTAssertFalse(missing.isValid)
            receive(CameraFrame(pixels: pixels, hostTime: missing))
            assertStopped(finder, phone)
            XCTAssertEqual(frames, 1)
        }

        @MainActor
        func testSharingRejectsPhoneFramesQueuedWhilePrivateOrUnderPreviousConsent() async throws {
            let (finder, phone, fresh) = try await preview()
            defer { finder.stop() }
            var buffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
            let earlier = try XCTUnwrap(buffer)
            var sent = [CVPixelBuffer]()
            finder.onFrame = { sent.append($0) }
            let privateFrame = try phone.queued(earlier)
            await finder.startSharing().value
            XCTAssertTrue(finder.sharing)
            privateFrame()
            XCTAssertTrue(sent.isEmpty, "A queued private frame reached Live.")
            let firstShare = try phone.queued(earlier)
            finder.stopSharing()
            firstShare()
            await finder.startSharing().value
            firstShare()
            XCTAssertTrue(sent.isEmpty, "A queued frame crossed into the next sharing interval.")
            let current = try phone.queued(fresh)
            current()
            XCTAssertEqual(sent.count, 1)
            XCTAssertTrue(sent.first === fresh)
            finder.stop()
            current()
            XCTAssertEqual(sent.count, 1)
        }

        @MainActor
        private func retryStalePreview(share: Bool) async throws {
            let log = FieldLog(pathMonitor: { nil }, notifications: NotificationCenter())
            log.mode = share ? .video : .snapshot
            log.start()
            defer { log.stop() }
            log.observeNetwork(.wifi)
            let (finder, phone, pixels) = try await preview(log: log)
            defer { finder.stop() }
            let call = share ? log.beginLiveMeasurements() : nil
            finder.onFrame = { _ in log.record("Shared video frame") }
            // A frozen preview can still be tapped between the freshness
            // threshold (1.5 s) and the camera watchdog (4 s).
            try await Task.sleep(for: .milliseconds(1650))
            if share { await finder.startSharing().value } else { await finder.take().value }
            XCTAssertNotNil(finder.problem)
            XCTAssertNil(finder.snapshot)
            XCTAssertFalse(finder.sharing)
            let deliver = try XCTUnwrap(phone.frame)
            deliver(pixels)
            if share {
                let call = try XCTUnwrap(call)
                await finder.startSharing().value
                XCTAssertTrue(finder.sharing)
                deliver(pixels)
                log.recordLiveReply(to: log.liveQuestion())
                finder.stop()
                call.traffic(42)
                call.finish(2)
            } else {
                await finder.take().value
                XCTAssertNotNil(finder.snapshot)
                log.recordTaskEvent("Task submitted", source: .phone)
                log.recordTaskEvent("Media payload · 321 B")
                log.recordTaskEvent("Time to task result · 600 ms")
            }
            XCTAssertNil(finder.problem)
            log.observation = .clear
            log.stop()
            let rejection = share ? "Stale preview · video rejected" : "Stale preview · still rejected"
            XCTAssertEqual(log.entries.filter { $0.label == rejection }.count, 1)
            XCTAssertTrue(log.comparison.contains("Eligible 0 of 1 · Failed or interrupted 1"), log.comparison)
        }

        @MainActor
        func testVoiceTrialUsesTheTapEvenIfSelectionFinishesAfterConnection() async throws {
            var now = 0.0
            let log = FieldLog(pathMonitor: { nil }, clock: { now })
            log.mode = .voice
            for alreadyConnected in [false, true] {
                log.start()
                log.observeNetwork(.wifi)
                let (finder, _, _) = try await preview(log: log)
                let early = alreadyConnected ? log.beginLiveMeasurements() : nil
                let pending = finder.take()
                let call = try XCTUnwrap(early ?? log.beginLiveMeasurements())
                await pending.value
                XCTAssertNotNil(finder.snapshot)
                log.recordTaskEvent("Task submitted", source: .phone)
                log.recordTaskEvent("Media payload · 321 B")
                log.recordTaskEvent("Time to task result · 600 ms")
                log.record("Time to live reply · 70 ms")
                call.traffic(10)
                call.finish(80)
                now += 120
                log.observation = .clear
                log.stop()
                XCTAssertEqual(log.history[0].contains("Eligible for comparison"), alreadyConnected)
            }
            XCTAssertTrue(log.comparison.contains("Eligible 1 of 2"))
        }

        @MainActor
        func testStaleCaptureRetryStaysOutOfMatchedTrials() async throws {
            try await retryStalePreview(share: false)
        }

        @MainActor
        func testStaleShareRetryStaysOutOfMatchedTrials() async throws {
            try await retryStalePreview(share: true)
        }

        @MainActor
        func testRevocationStopsSharingBeforeAnotherFrame() async throws {
            let (finder, phone, pixels) = try await preview()
            defer { finder.stop() }
            let deliver = try XCTUnwrap(phone.frame)
            var frames = 0
            var video = [Bool]()
            finder.onFrame = { _ in frames += 1 }
            finder.onVideo = { video.append($0) }
            await finder.startSharing().value
            deliver(pixels)
            XCTAssertEqual(frames, 1)
            let requests = phone.requests
            phone.authorized = false
            deliver(pixels)
            deliver(pixels)
            assertStopped(finder, phone)
            XCTAssertEqual(frames, 1)
            XCTAssertEqual(video, [true, false])
            XCTAssertEqual(phone.requests, requests)
        }

        @MainActor
        func testSilentFeedDetectsRevocationBeforeStallTimeout() async throws {
            let (finder, phone, _) = try await preview()
            defer { finder.stop() }
            var video = [Bool]()
            finder.onVideo = { video.append($0) }
            await finder.startSharing().value
            XCTAssertTrue(finder.sharing)
            phone.authorized = false
            // No further callback. The ordinary stale-preview timeout is four seconds.
            let deadline = ContinuousClock.now + .seconds(3)
            while finder.active && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            assertStopped(finder, phone)
            XCTAssertEqual(video, [true, false])
        }

        @MainActor
        func testRevocationPreventsTakingThePreview() async throws {
            let (finder, phone, _) = try await preview()
            defer { finder.stop() }
            phone.authorized = false
            await finder.take().value
            assertStopped(finder, phone)
        }

        @MainActor
        func testRevocationPreventsStartingVideo() async throws {
            let (finder, phone, _) = try await preview()
            defer { finder.stop() }
            var video = [Bool]()
            finder.onVideo = { video.append($0) }
            phone.authorized = false
            await finder.startSharing().value
            assertStopped(finder, phone)
            XCTAssertFalse(video.contains(true))
        }

        @MainActor
        func testDismissedCaptureCannotAttachToNextRequest() async throws {
            let (finder, _, _) = try await preview()
            defer { finder.stop() }
            let pending = finder.take()
            finder.remove()
            await pending.value
            XCTAssertTrue(finder.active)
            XCTAssertNil(finder.snapshot)
            XCTAssertNil(finder.origin)
            let original = try XCTUnwrap(finder.image)
            finder.problem = "No recent frame."
            await finder.take().value
            XCTAssertNil(finder.problem)
            XCTAssertTrue(finder.snapshot === original)
            XCTAssertEqual(finder.origin, "iPhone")
        }

        @MainActor
        func testRestoredPermissionRequiresFreshCaptureAndIgnoresLateCallbacks() async throws {
            let (finder, phone, pixels) = try await preview()
            defer { finder.stop() }
            let oldFrame = try XCTUnwrap(phone.frame)
            let oldError = try XCTUnwrap(phone.report)
            var frames = 0
            finder.onFrame = { _ in frames += 1 }
            await finder.startSharing().value
            XCTAssertTrue(finder.sharing)
            phone.authorized = false
            oldFrame(pixels)
            assertStopped(finder, phone)
            phone.authorized = true
            oldFrame(pixels)
            await Task.yield()
            assertStopped(finder, phone)
            XCTAssertEqual(phone.starts, 1)
            XCTAssertEqual(frames, 0)

            await finder.start()
            let freshFrame = try XCTUnwrap(phone.frame)
            oldFrame(pixels)
            oldError("Old camera error")
            XCTAssertNil(finder.image)
            XCTAssertNil(finder.problem)
            XCTAssertTrue(finder.active)
            freshFrame(pixels)
            XCTAssertNotNil(finder.image)
            XCTAssertFalse(finder.sharing)
            XCTAssertEqual(frames, 0)
            await finder.startSharing().value
            oldFrame(pixels)
            XCTAssertEqual(frames, 0)
            freshFrame(pixels)
            XCTAssertEqual(frames, 1)
        }
    }
#endif
