#if DEBUG
    import AVFoundation
    import XCTest
    @testable import CodexDisplay

    final class DictationRouteTests: XCTestCase {
        @MainActor
        func testRemovalDuringHandsFreeActivationCannotAuthorizeRecording() async {
            let center = NotificationCenter()
            let io = SilentSpeechIO()
            let speech = Speech(io: io, notifications: center)
            defer { speech.stop() }
            io.onPrepare = { [weak io] in
                io?.privateOutputs = ["HFP"]
                io?.switchedToHandsFree = true
                center.post(
                    name: AVAudioSession.routeChangeNotification, object: nil,
                    userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
            }
            await speech.dictate(headphones: true)
            await Task { @MainActor in }.value
            XCTAssertEqual(io.dictations, 0)
            XCTAssertFalse(speech.requesting || speech.listening || io.active)
        }

        @MainActor
        func testResetImmediatelyRejectsWordsEvenBeforeTheMainActorHandlesIt() async throws {
            let center = NotificationCenter()
            let io = SilentSpeechIO()
            let speech = Speech(io: io, notifications: center)
            defer { speech.stop() }
            var words = [String]()
            speech.onWords = { words.append($0) }
            await speech.dictate(headphones: true)
            let receive = try XCTUnwrap(io.receive)
            center.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
            receive("Discard", false, false)
            await Task { @MainActor in }.value
            XCTAssertTrue(words.isEmpty)
            XCTAssertFalse(speech.listening || io.active)
            await speech.dictate(headphones: true)
            let retry = try XCTUnwrap(io.receive)
            retry("Retry", true, false)
            XCTAssertEqual(words, ["Retry"])
        }

        @MainActor
        func testOnlyConfirmedHandsFreeTransitionMayChangeOutputDuringDictationSetup() async {
            for confirmed in [false, true] {
                let io = SilentSpeechIO()
                let speech = Speech(io: io)
                defer { speech.stop() }
                io.onPrepare = { [weak io] in
                    io?.privateOutputs = ["HFP"]
                    io?.switchedToHandsFree = confirmed
                }
                await speech.dictate(headphones: true)
                speech.routeChanged()
                XCTAssertEqual(io.dictations, confirmed ? 1 : 0)
                XCTAssertEqual(speech.listening, confirmed)
                io.privateOutputs = ["B"]
                speech.routeChanged()
                XCTAssertFalse(speech.listening || io.active)
            }
        }

        @MainActor
        func testChangedInputCannotContributeWordsBeforeRouteNotification() async throws {
            let io = SilentSpeechIO()
            let speech = Speech(io: io)
            defer { speech.stop() }
            speech.onWords = { _ in XCTFail("Accepted words from a replaced input.") }
            await speech.dictate(headphones: false)
            let receive = try XCTUnwrap(io.receive)
            io.inputIDs = ["other"]
            receive("Stale words", false, false)
            XCTAssertFalse(speech.listening || io.active)
        }

        @MainActor
        func testPhoneDictationRechecksHeadsetAfterPermissionWithoutNotification() async {
            // The phone camera permits speaker use, but the tap happened on headset A.
            let replacements: [Set<String>?] = [nil, ["B"]]
            for destination in replacements {
                let io = SilentSpeechIO()
                let speech = Speech(io: io)
                defer { speech.stop() }
                let changeRoute: () async -> Bool = { [weak io] in
                    io?.privateOutputs = destination
                    return true
                }
                if destination == nil {
                    io.microphonePermission = changeRoute
                } else {
                    io.speechPermission = changeRoute
                }
                await speech.dictate(headphones: false)
                XCTAssertEqual(io.dictations, 0)
                XCTAssertFalse(speech.requesting || speech.listening || io.active)
            }
        }

        @MainActor
        func testRemovalDuringSpeechPermissionCancelsEvenAfterSameHeadsetReconnects() async {
            let io = SilentSpeechIO()
            let speech = Speech(io: io)
            defer { speech.stop() }
            io.speechPermission = { [weak speech, weak io] in
                io?.privateOutputs = nil
                // The queued removal notification arrives after the route recovers.
                io?.privateOutputs = ["A"]
                speech?.routeChanged(removed: true)
                return true
            }
            await speech.dictate(headphones: true)
            speech.routeChanged()
            XCTAssertEqual(io.dictations, 0)
            XCTAssertFalse(speech.requesting || speech.listening || io.active)
        }

        @MainActor
        func testInterruptionDuringSpeechPermissionPreventsDictation() async {
            let io = SilentSpeechIO()
            let speech = Speech(io: io)
            defer { speech.stop() }
            var interruptions = 0
            speech.onInterruption = { interruptions += 1 }
            io.speechPermission = { [weak speech] in
                speech?.interrupted()
                return true
            }
            await speech.dictate(headphones: true)
            XCTAssertEqual(interruptions, 1)
            XCTAssertEqual(io.dictations, 0)
            XCTAssertFalse(speech.requesting || speech.listening || io.active)
        }

        @MainActor
        func testLateMicrophoneDenialAfterStopDoesNotReportAnError() async {
            let io = SilentSpeechIO()
            let speech = Speech(io: io)
            defer { speech.stop() }
            speech.onError = { _ in XCTFail("A cancelled permission request raised an alert.") }
            io.microphonePermission = { [weak speech] in
                speech?.stop()
                return false
            }
            await speech.dictate(headphones: true)
            XCTAssertEqual(io.dictations, 0)
            XCTAssertFalse(speech.requesting || speech.listening || io.active)
        }

        @MainActor
        func testReplacingMicOrHeadsetStopsDictationAndLateResultsCannotAffectRetry() async throws {
            for replaceMic in [true, false] {
                let io = SilentSpeechIO()
                let speech = Speech(io: io)
                defer { speech.stop() }
                var words = [String]()
                speech.onWords = { words.append($0) }
                await speech.dictate(headphones: true)
                let late = try XCTUnwrap(io.receive)
                XCTAssertTrue(speech.listening && io.active)
                if replaceMic {
                    io.inputIDs = ["other"]
                } else {
                    io.privateOutputs = ["B"]
                }
                speech.routeChanged()
                XCTAssertFalse(speech.listening || io.active)
                io.inputIDs = ["mic"]
                io.privateOutputs = ["A"]
                speech.routeChanged()
                XCTAssertFalse(speech.listening || io.active)
                XCTAssertEqual(io.dictations, 1)

                await speech.dictate(headphones: true)
                XCTAssertEqual(io.dictations, 2)
                speech.onError = { _ in XCTFail("The previous dictation raised an alert during retry.") }
                late("Old result", true, true)
                XCTAssertTrue(speech.listening && io.active)
                let current = try XCTUnwrap(io.receive)
                current("Fresh result", true, false)
                XCTAssertEqual(words, ["Fresh result"])
                XCTAssertFalse(speech.listening || io.active)
            }
        }

        @MainActor
        func testUnchangedRouteAllowsPartialAndFinalResults() async throws {
            let io = SilentSpeechIO()
            let speech = Speech(io: io)
            defer { speech.stop() }
            var words = [String]()
            speech.onWords = { words.append($0) }
            speech.onError = { _ in XCTFail("A stable route interrupted dictation.") }
            io.speechPermission = { [weak speech] in
                speech?.routeChanged()
                return true
            }
            await speech.dictate(headphones: true)
            let receive = try XCTUnwrap(io.receive)
            receive("Read", false, false)
            speech.routeChanged()
            XCTAssertTrue(speech.listening && io.active)
            receive("Read the marker", true, false)
            XCTAssertEqual(words, ["Read", "Read the marker"])
            XCTAssertEqual(io.dictations, 1)
            XCTAssertFalse(speech.requesting || speech.listening || io.active)
        }
    }
#endif
