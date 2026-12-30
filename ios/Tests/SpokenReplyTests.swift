#if DEBUG
    import AVFoundation
    import XCTest
    @testable import CodexDisplay

    // Only call delegate methods. SilentSpeechIO never renders audio.
    final class SpokenReplyTests: XCTestCase {
        @MainActor
        func testAutomaticPreviewEndsAtAWordAndIncludesThePhoneCueWithinTheLimit() async throws {
            let io = SilentSpeechIO()
            let speech = Speech(io: io)
            defer { speech.stop() }
            let answer = String(repeating: "lantern ", count: 160) + "Final item"
            speech.speak(answer, headphones: true, destination: speech.destination)
            let line = try XCTUnwrap(io.line)
            XCTAssertLessThanOrEqual(line.speechString.count, 1200)
            XCTAssertTrue(line.speechString.hasPrefix("lantern "))
            XCTAssertTrue(line.speechString.hasSuffix("lantern. The rest is on your iPhone."))
            speech.speechSynthesizer(AVSpeechSynthesizer(), didFinish: line)
            await Task { @MainActor in }.value
            XCTAssertEqual(io.playbacks, 1)
            XCTAssertFalse(speech.speaking || io.active)
        }

        @MainActor
        func testExactLimitNeedsNoCue() throws {
            let io = SilentSpeechIO()
            let speech = Speech(io: io)
            defer { speech.stop() }
            let answer = String(repeating: "a", count: 1200)
            speech.speak(answer, headphones: true, destination: speech.destination)
            XCTAssertEqual(try XCTUnwrap(io.line).speechString, answer)
        }

        @MainActor
        func testManualReadSpeaksTheWholeAnswerWithOneSessionAndTiming() async throws {
            let io = SilentSpeechIO()
            let speech = Speech(io: io)
            defer { speech.stop() }
            let synth = AVSpeechSynthesizer()
            let answer = String(repeating: "bring tea ", count: 119)
                + String(repeating: "👩🏽‍🚀", count: 1250) + " Final item."
            var timings = 0
            speech.speak(answer, headphones: true) { _ in timings += 1 }
            var heard = ""
            for _ in 0..<5 where speech.speaking {
                let line = try XCTUnwrap(io.line)
                XCTAssertTrue(io.active)
                XCTAssertLessThanOrEqual(line.speechString.count, 1200)
                if heard.isEmpty { XCTAssertTrue(line.speechString.hasSuffix("tea ")) }
                heard += line.speechString
                speech.speechSynthesizer(synth, didStart: line)
                await Task { @MainActor in }.value
                speech.speechSynthesizer(synth, didFinish: line)
                speech.speechSynthesizer(synth, didFinish: line)
                await Task { @MainActor in }.value
            }
            XCTAssertTrue(heard == answer)
            XCTAssertEqual(timings, 1)
            XCTAssertEqual(io.preparations, [true])
            XCTAssertFalse(speech.speaking || io.active)
        }

        @MainActor
        func testStopOrInterruptionDiscardsTheRemainderAndLateCallbacks() async throws {
            for interrupt in [false, true] {
                let io = SilentSpeechIO()
                let speech = Speech(io: io)
                defer { speech.stop() }
                let synth = AVSpeechSynthesizer()
                speech.speak(String(repeating: "word ", count: 800), headphones: true)
                let first = try XCTUnwrap(io.line)
                speech.speechSynthesizer(synth, didFinish: first)
                await Task { @MainActor in }.value
                let second = try XCTUnwrap(io.line)
                if interrupt { speech.interrupted() } else { speech.stop() }
                speech.speak("New answer", headphones: true)
                speech.speechSynthesizer(synth, didFinish: second)
                speech.speechSynthesizer(synth, didCancel: second)
                await Task { @MainActor in }.value
                XCTAssertEqual(io.playbacks, 3)
                XCTAssertEqual(io.line?.speechString, "New answer")
            }
        }

        @MainActor
        func testChangedHeadsetBlocksNextChunkEvenBeforeRouteNotification() async throws {
            let io = SilentSpeechIO()
            let speech = Speech(io: io)
            defer { speech.stop() }
            var errors = 0
            speech.onError = { _ in errors += 1 }
            speech.speak(String(repeating: "word ", count: 500), headphones: true)
            let first = try XCTUnwrap(io.line)
            io.privateOutputs = ["B"]
            speech.speechSynthesizer(AVSpeechSynthesizer(), didFinish: first)
            await Task { @MainActor in }.value
            XCTAssertEqual(errors, 1)
            XCTAssertEqual(io.playbacks, 1)
            XCTAssertFalse(speech.speaking || io.active)
        }

        @MainActor
        func testNoExternalMixedOrMissingRouteCanReceivePhoneAudio() {
            let routes: [[(AVAudioSession.Port, String)]] = [
                [(.airPlay, "external")], [(.HDMI, "display")],
                [(.headphones, "A"), (.builtInSpeaker, "phone")], [],
            ]
            for outputs in routes {
                let io = SilentSpeechIO()
                io.privateOutputs = nil
                let speech = Speech(io: io)
                defer { speech.stop() }
                let phone = speech.destination
                io.otherOutputs = outputs
                speech.speak("Automatic", headphones: false, destination: phone)
                speech.speak("Manual", headphones: false)
                XCTAssertEqual(io.playbacks, 0)
                XCTAssertTrue(io.preparations.isEmpty)
                XCTAssertFalse(speech.speaking || io.active)
            }
        }

        @MainActor
        func testPhoneRouteMustMatchAtSubmissionActivationAndWhileSpeaking() {
            let io = SilentSpeechIO()
            io.privateOutputs = nil
            let speech = Speech(io: io)
            defer { speech.stop() }
            let phone = speech.destination
            io.otherOutputs = [(.builtInSpeaker, "replacement")]
            speech.speak("Delayed", headphones: false, destination: phone)
            XCTAssertTrue(io.preparations.isEmpty)
            io.onPrepare = { [weak io] in io?.otherOutputs = [(.airPlay, "external")] }
            speech.speak("Manual", headphones: false)
            XCTAssertEqual(io.playbacks, 0)
            io.onPrepare = nil
            io.otherOutputs = [(.builtInSpeaker, "phone")]
            speech.speak("Manual", headphones: false)
            XCTAssertTrue(speech.speaking && io.active)
            io.otherOutputs = [(.airPlay, "external")]
            speech.routeChanged()
            XCTAssertFalse(speech.speaking || io.active)
        }
    }
#endif
