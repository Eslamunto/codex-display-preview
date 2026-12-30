#if DEBUG
    import AVFoundation
    import XCTest
    @testable import CodexDisplay

    final class PlaybackRouteTests: XCTestCase {
        private func removeHeadset(_ center: NotificationCenter) {
            center.post(
                name: AVAudioSession.routeChangeNotification, object: nil,
                userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue]
            )
        }

        @MainActor
        func testQueuedRemovalCannotCancelExplicitRetryOnAnotherHeadset() async {
            let center = NotificationCenter()
            let io = SilentSpeechIO()
            let speech = Speech(io: io, notifications: center)
            defer { speech.stop() }
            speech.speak("Earlier", headphones: true)
            let observed = expectation(description: "Removal handled")
            speech.onRouteChange = { _ in observed.fulfill() }
            speech.onError = { _ in XCTFail("The old headset interrupted the retry") }
            removeHeadset(center)
            io.privateOutputs = ["B"]
            speech.speak("New tap", headphones: true)
            await fulfillment(of: [observed], timeout: 2)
            XCTAssertTrue(speech.playingPrivately && io.active)
            XCTAssertEqual(io.line?.speechString, "New tap")
            XCTAssertEqual(io.playbacks, 2)
        }

        @MainActor
        func testQueuedInterruptionOrResetCannotCancelFreshTap() async {
            for reset in [true, false] {
                let center = NotificationCenter()
                let io = SilentSpeechIO()
                let speech = Speech(io: io, notifications: center)
                defer { speech.stop() }
                let observed = expectation(description: "Interruption handled")
                speech.onRouteChange = { _ in observed.fulfill() }
                speech.onInterruption = { XCTFail("An earlier interruption cancelled the new tap") }
                speech.speak("Earlier", headphones: true)
                if reset {
                    center.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
                } else {
                    center.post(
                        name: AVAudioSession.interruptionNotification, object: nil,
                        userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
                }
                speech.speak("Retry", headphones: true)
                await fulfillment(of: [observed], timeout: 2)
                XCTAssertTrue(speech.playingPrivately && io.active)
                XCTAssertEqual(io.line?.speechString, "Retry")
            }
        }

        @MainActor
        func testQueuedRemovalBlocksSubmittedAudioBeforeItsCallbackAndAllowsFreshSubmission() async {
            let center = NotificationCenter()
            let io = SilentSpeechIO()
            let speech = Speech(io: io, notifications: center)
            defer { speech.stop() }
            let earlier = speech.destination
            let observed = expectation(description: "Removal handled")
            speech.onRouteChange = { _ in observed.fulfill() }
            // The same port is already back, but the queued loss must withdraw earlier consent.
            removeHeadset(center)
            speech.speak("Old answer", headphones: true, destination: earlier)
            XCTAssertEqual(io.playbacks, 0)
            XCTAssertTrue(io.preparations.isEmpty)
            let fresh = speech.destination
            speech.speak("New answer", headphones: true, destination: fresh)
            await fulfillment(of: [observed], timeout: 2)
            XCTAssertEqual(io.playbacks, 1)
            XCTAssertTrue(speech.playingPrivately && io.active)
        }

        @MainActor
        func testDisconnectDuringActivationNeverQueuesSpeechOnTheReturnedRoute() async {
            let center = NotificationCenter()
            let io = SilentSpeechIO()
            let speech = Speech(io: io, notifications: center)
            defer { speech.stop() }
            io.onPrepare = { self.removeHeadset(center) }
            speech.speak("Interrupted", headphones: true)
            XCTAssertEqual(io.playbacks, 0)
            XCTAssertFalse(io.active || speech.speaking)
            await Task { @MainActor in }.value
            XCTAssertEqual(io.playbacks, 0)
        }

        @MainActor
        func testDelayedPlaybackUsesSubmittedRouteEvenAfterEligibilityCheck() {
            let io = SilentSpeechIO()
            let speech = Speech(io: io)
            defer { speech.stop() }
            let submitted = speech.destination
            io.privateOutputs = ["B"]
            speech.speak("Fixture", headphones: true, destination: submitted)
            XCTAssertTrue(io.preparations.isEmpty)
            XCTAssertEqual(io.playbacks, 0)

            io.privateOutputs = nil
            let phone = speech.destination
            io.onPrepare = { [weak io] in io?.privateOutputs = ["B"] }
            speech.speak("Fixture", headphones: false, destination: phone)
            XCTAssertEqual(io.playbacks, 0)
            XCTAssertFalse(io.active)
        }

        @MainActor
        func testAudioNotificationsSeparateCategoryChangesRemovalAndReset() async {
            let center = NotificationCenter()
            let io = SilentSpeechIO()
            let speech = Speech(io: io, notifications: center)
            defer { speech.stop() }
            speech.speak("Fixture", headphones: true)
            let category = expectation(description: "Unchanged category processed")
            speech.onRouteChange = { lost in
                XCTAssertFalse(lost)
                category.fulfill()
            }
            center.post(
                name: AVAudioSession.routeChangeNotification, object: nil,
                userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.categoryChange.rawValue]
            )
            await fulfillment(of: [category], timeout: 2)
            XCTAssertTrue(speech.speaking)
            speech.onRouteChange = nil
            let removal = expectation(description: "Old device lost")
            speech.onError = { _ in removal.fulfill() }
            center.post(
                name: AVAudioSession.routeChangeNotification, object: nil,
                userInfo: [
                    AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
                ])
            await fulfillment(of: [removal], timeout: 2)
            XCTAssertFalse(io.active || speech.speaking)
            let reset = expectation(description: "Media reset")
            speech.onInterruption = { reset.fulfill() }
            speech.speak("Fresh tap", headphones: true)
            center.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
            await fulfillment(of: [reset], timeout: 2)
            XCTAssertFalse(io.active || speech.speaking)
            XCTAssertEqual(io.playbacks, 2)
        }

        @MainActor
        func testCancelledUtteranceEndsOnlyItsOwnPlayback() async throws {
            let io = SilentSpeechIO()
            let speech = Speech(io: io)
            defer { speech.stop() }
            let synth = AVSpeechSynthesizer()
            speech.speak("Previous", headphones: true)
            let old = try XCTUnwrap(io.line)
            speech.speak("Current", headphones: true)
            let current = try XCTUnwrap(io.line)
            speech.speechSynthesizer(synth, didCancel: old)
            await Task { @MainActor in }.value
            XCTAssertTrue(speech.speaking && io.active)
            speech.speechSynthesizer(synth, didCancel: current)
            await Task { @MainActor in }.value
            XCTAssertFalse(speech.speaking || io.active)
        }

        @MainActor
        func testHeadsetReplacementDuringActivationBlocksPlayback() {
            let io = SilentSpeechIO()
            let speech = Speech(io: io)
            defer { speech.stop() }
            io.onPrepare = { [weak io] in io?.privateOutputs = ["B"] }
            speech.speak("Fixture", headphones: false)
            XCTAssertEqual(io.preparations, [true])
            XCTAssertEqual(io.playbacks, 0)
            XCTAssertFalse(speech.speaking || io.active)
        }

        @MainActor
        func testRemovalStopsActiveSpeechEvenIfHeadsetReturnedBeforeCallback() {
            let io = SilentSpeechIO()
            let speech = Speech(io: io)
            defer { speech.stop() }
            speech.speak("Fixture", headphones: true)
            XCTAssertTrue(speech.speaking && io.active)
            io.privateOutputs = nil
            io.privateOutputs = ["A"]
            speech.routeChanged(removed: true)
            speech.routeChanged()
            XCTAssertFalse(speech.speaking || io.active)
            XCTAssertEqual(io.playbacks, 1)
        }

        @MainActor
        func testPlaybackStartRechecksTheOutputBeforeRecordingTiming() async throws {
            let io = SilentSpeechIO()
            let speech = Speech(io: io)
            defer { speech.stop() }
            var timings = 0
            speech.speak("Fixture", headphones: true) { _ in timings += 1 }
            let line = try XCTUnwrap(io.line)
            io.privateOutputs = nil
            // Deliver only the delegate callback. Never call synth.speak.
            speech.speechSynthesizer(AVSpeechSynthesizer(), didStart: line)
            await Task { @MainActor in }.value
            XCTAssertEqual(timings, 0)
            XCTAssertFalse(speech.speaking || io.active)
        }

        @MainActor
        func testExplicitPhonePlaybackRemainsAvailableAndCannotResumeOnInterruption() {
            let io = SilentSpeechIO()
            io.privateOutputs = nil
            let speech = Speech(io: io)
            defer { speech.stop() }
            speech.speak("Fixture", headphones: false)
            XCTAssertEqual(io.preparations, [false])
            XCTAssertTrue(speech.speaking && io.active)
            speech.interrupted()
            speech.routeChanged()
            XCTAssertFalse(speech.speaking || io.active)
            XCTAssertEqual(io.playbacks, 1)
        }
    }
#endif
