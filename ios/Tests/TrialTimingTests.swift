#if DEBUG
    import XCTest
    @testable import CodexDisplay

    /// Drive only transcript callbacks. No microphone, network probe or Live call.
    final class TrialTimingTests: XCTestCase {
        @MainActor
        private func makeStudio() -> Studio {
            Studio(speech: Speech(io: SilentSpeechIO()), phone: SyntheticPhoneInput())
        }

        @MainActor
        private func samples(_ studio: Studio) -> [FieldLog.Entry] {
            studio.log.entries.filter { $0.label.hasPrefix("Time to live reply · ") }
        }

        @MainActor
        func testFailedQuestionCannotSupplyReplyTimingForRetry() {
            let studio = makeStudio()
            studio.log.start()
            defer { studio.log.stop() }
            studio.live.onUserTranscript?("Interrupted question")
            studio.live.onError?("Headset disconnected")
            studio.live.onReply?("Ready again")
            XCTAssertEqual(studio.reply, "Ready again")
            XCTAssertTrue(samples(studio).isEmpty)
        }

        @MainActor
        func testUpdatedTranscriptCannotMoveAnEarlierQuestionIntoTheTrial() {
            let studio = makeStudio()
            // The trial boundary separates the two callbacks without sleeps.
            studio.live.onUserTranscript?("Read")
            studio.log.start()
            defer { studio.log.stop() }
            studio.live.onUserTranscript?("Read the heading")
            studio.live.onReply?("Packing list")
            XCTAssertEqual(studio.question, "Read the heading")
            XCTAssertTrue(samples(studio).isEmpty)
        }

        @MainActor
        func testFreshQuestionAfterFailureTimesOnlyTheFirstReplyTranscript() {
            let studio = makeStudio()
            studio.live.onUserTranscript?("Old question")
            studio.live.onError?("Headset disconnected")
            studio.log.start()
            defer { studio.log.stop() }
            studio.live.onUserTranscript?("New")
            studio.live.onUserTranscript?("New question")
            studio.live.onReply?("New")
            XCTAssertEqual(samples(studio).count, 1)
            studio.live.onReply?("New answer")
            XCTAssertEqual(studio.reply, "New answer")
            XCTAssertEqual(samples(studio).count, 1)
        }
    }
#endif
