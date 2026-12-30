#if DEBUG
    import XCTest
    @testable import CodexDisplay

    /// Synthetic evidence only. No sensors, network, media or service requests.
    final class TrialComparisonTests: XCTestCase {
        @MainActor
        private final class Trial {
            var time = 0.0
            lazy var log = FieldLog(pathMonitor: { nil }, clock: { [unowned self] in time })

            func start(_ source: LensSource = .phone, path: FieldLog.Network? = .wifi, frame: Int = 40) {
                log.start()
                if let path { log.observeNetwork(path) }
                log.record("Opening " + source.rawValue)
                log.record("\(source.rawValue) first frame · \(frame) ms")
            }

            func still(_ source: LensSource = .phone, result: Int? = 600, origin: LensSource? = .phone) {
                log.record("Still requested")
                log.record("Closed " + source.rawValue)
                log.record("Frame selected · " + source.rawValue)
                log.recordTaskEvent("Task submitted", source: origin)
                log.recordTaskEvent("Media payload · 321 B")
                if let result { log.recordTaskEvent("Time to task result · \(result) ms") }
            }

            func end(_ outcome: FieldLog.Observation = .clear, seconds: Double = 120) {
                time += seconds
                log.observation = outcome
                log.stop()
            }
        }

        @MainActor
        func testTwoMinuteRunsMatchOnlyAfterRatingAndKeepActualDuration() throws {
            let t = Trial()
            t.log.twoMinuteTrial = true
            for index in 1...2 {
                t.start()
                t.still()
                t.time += 119.5
                t.log.tick()
                XCTAssertEqual(t.log.secondsRemaining, 1)
                XCTAssertNil(t.log.timedResult)
                t.time += 0.5
                t.log.tick()
                XCTAssertFalse(t.log.running)
                XCTAssertNil(t.log.secondsRemaining)
                let result = try XCTUnwrap(t.log.timedResult)
                XCTAssertEqual(result.seconds, 120)
                XCTAssertEqual(result.outcome, .untested)
                XCTAssertFalse(t.log.comparison.contains("Matched runs"))
                t.log.rate(.clear, trial: result.id)
                XCTAssertTrue(t.log.comparison.contains("Eligible \(index) of \(index)"))
            }
            XCTAssertTrue(t.log.comparison.contains("Matched runs · 2"))
            t.start()
            t.still()
            t.time += 126
            t.log.tick()
            let late = try XCTUnwrap(t.log.timedResult)
            t.log.rate(.clear, trial: late.id)
            XCTAssertEqual(late.seconds, 126)
            XCTAssertTrue(t.log.report.contains("126 s"))
            XCTAssertTrue(t.log.comparison.contains("Eligible 2 of 3"))
            XCTAssertTrue(t.log.report.contains("Outside 120 s target"))
        }

        @MainActor
        func testEarlyFinishAndOldRatingCannotChangeANewMeasurement() throws {
            let t = Trial()
            t.log.twoMinuteTrial = true
            t.start()
            t.still()
            t.end(seconds: 90)
            let first = try XCTUnwrap(t.log.timedResult)
            XCTAssertEqual(first.seconds, 90)
            XCTAssertTrue(t.log.comparison.contains("Eligible 0 of 1"))
            t.start()
            t.still()
            t.log.rate(.failed, trial: first.id)
            t.time += 120
            t.log.tick()
            let current = try XCTUnwrap(t.log.timedResult)
            t.log.rate(.failed, trial: first.id)
            XCTAssertEqual(t.log.timedResult?.outcome, .untested)
            XCTAssertFalse(t.log.report.contains(" · Failed\n"))
            t.log.clear()
            t.log.rate(.clear, trial: current.id)
            XCTAssertNil(t.log.timedResult)
            XCTAssertTrue(t.log.report.isEmpty)
            t.log.twoMinuteTrial = false
            t.start()
            t.time += 121
            t.log.tick()
            XCTAssertTrue(t.log.running)
            XCTAssertNil(t.log.secondsRemaining)
            t.time += 1079
            t.log.tick()
            XCTAssertFalse(t.log.running)
            XCTAssertNil(t.log.timedResult)
        }

        @MainActor
        func testTimerCannotConfirmUsageOrCloseAnActiveCall() throws {
            let t = Trial()
            t.log.mode = .video
            t.log.twoMinuteTrial = true
            t.start()
            let call = try XCTUnwrap(t.log.beginLiveMeasurements())
            t.log.liveState = { (true, true) }
            t.log.record("Live video started")
            t.log.record("Shared video frame")
            t.time = 120
            t.log.tick()
            let result = try XCTUnwrap(t.log.timedResult)
            XCTAssertEqual(result.reminder(liveConnected: false), "Measurement ended · Rate in Field tests")
            XCTAssertEqual(result.reminder(liveConnected: true), "Live active · End the call to stop charges")
            t.log.rate(.clear, trial: result.id)
            let rated = try XCTUnwrap(t.log.timedResult)
            XCTAssertEqual(rated.reminder(liveConnected: true), result.reminder(liveConnected: true))
            XCTAssertNil(rated.reminder(liveConnected: false))
            let report = t.log.report
            XCTAssertTrue(report.contains("trial ended during call"))
            XCTAssertTrue(report.contains("Partial capture or call"))
            XCTAssertFalse(report.contains("est. $"))
            call.traffic(33)
            call.finish(140)
            XCTAssertEqual(report, t.log.report)
        }

        @MainActor
        func testCaptureBeforeFirstRouteSampleCannotCountAsStableWiFi() {
            let t = Trial()
            t.start()
            t.still()
            t.end()
            t.start(path: nil)
            t.still()
            t.log.observeNetwork(.wifi)
            t.end()
            XCTAssertTrue(t.log.comparison.contains("Eligible 1 of 2"))
            XCTAssertTrue(t.log.history[0].contains("Work began before network observation"))
            XCTAssertFalse(t.log.comparison.contains("Matched runs"))
        }

        @MainActor
        func testVoiceOnlyQuestionsDoNotTimeVideoAcrossSharingIntervals() throws {
            let t = Trial()
            t.log.mode = .video
            for restart in [false, true] {
                t.start()
                let call = try XCTUnwrap(t.log.beginLiveMeasurements())
                t.time += 1
                t.log.record("Live video started")
                t.log.record("Shared video frame")
                t.time += 3
                t.log.record("Live video stopped")
                if restart { t.log.record("Live video started") }
                t.time += 1
                let question = t.log.liveQuestion()
                t.time += 1
                if restart { t.log.record("Shared video frame") }
                t.log.recordLiveReply(to: question)
                if restart { t.log.record("Live video stopped") }
                t.log.record("Closed iPhone")
                call.traffic(64)
                call.finish(6)
                t.end(seconds: 114)
                XCTAssertTrue(t.log.history[0].contains("Time to live reply · 1000 ms"))
                XCTAssertTrue(t.log.history[0].contains("Missing Live reply"))
            }
            XCTAssertFalse(t.log.comparison.contains("Matched runs"))
        }

        @MainActor
        func testQuestionOnFreshVideoCanReceiveAnAnswerAfterVideoStops() throws {
            let t = Trial()
            t.log.mode = .video
            t.start()
            let call = try XCTUnwrap(t.log.beginLiveMeasurements())
            t.log.record("Live video started")
            t.log.record("Shared video frame")
            t.time = 1
            t.log.record("Live video stopped")
            let voice = t.log.liveQuestion()
            t.time = 2
            t.log.record("Live video started")
            t.log.record("Shared video frame")
            t.log.recordLiveReply(to: voice)
            let video = t.log.liveQuestion()
            t.time = 3
            t.log.record("Live video stopped")
            t.log.record("Closed iPhone")
            t.time = 4
            t.log.recordLiveReply(to: video)
            call.traffic(64)
            call.finish(4)
            t.end()
            XCTAssertTrue(t.log.report.contains("Eligible for comparison"))
            XCTAssertTrue(t.log.report.contains("Transcript 2000 ms"))
            XCTAssertFalse(t.log.report.contains("Transcript 1000 ms"))
        }

        @MainActor
        func testMatchedReportExcludesOpaqueDeviceValues() {
            let t = Trial()
            // A wearable roster value need not look like a UUID. Use invented
            // values only, including characters accepted in real diagnostic data.
            let token = "synthetic-Q7_x+42="
            for field in [token, "deviceId=\"\(token)\""] {
                t.log.firmware = field
                t.start(.glasses)
                t.log.record(field)
                t.log.record("Glasses first frame · \(field) ms")
                t.log.record("Stale preview · still rejected\n\(field)")
                t.log.recordTaskEvent("Media payload · \(field) B")
                t.still(.glasses, origin: .glasses)
                t.end()
            }
            let shared = t.log.report
            XCTAssertTrue(shared.contains("Matched runs · 2"))
            XCTAssertTrue(shared.contains("Result 600 ms (n=2)"))
            XCTAssertEqual(t.log.history.count, 2)
            XCTAssertFalse(shared.localizedCaseInsensitiveContains(token))
            XCTAssertFalse(shared.contains("deviceId"))
            XCTAssertFalse(t.log.entries.contains { $0.label.contains(token) })
            t.log.clear()
            XCTAssertTrue(t.log.report.isEmpty && t.log.firmware.isEmpty)
        }

        @MainActor
        func testMediansUseOnlyMeasuredTimesAndPreserveZero() {
            let t = Trial()
            t.start(frame: 0)
            t.still(result: 800)
            t.log.recordTaskEvent("Time to spoken reply · 900 ms")
            t.end()
            t.start(frame: 41)
            t.still(result: 600)
            t.end()
            let summary = t.log.report
            XCTAssertTrue(summary.contains("Matched runs · 2"))
            XCTAssertTrue(summary.contains("Frame 20.5 ms (n=2)"))
            XCTAssertTrue(summary.contains("Result 700 ms (n=2)"))
            XCTAssertTrue(summary.contains("Playback 900 ms (n=1)"))
            XCTAssertFalse(summary.contains("Transcript 0 ms"))
            t.log.clear()
            XCTAssertEqual(t.log.report, "")
        }

        @MainActor
        func testRouteAndCameraChangesSurviveTimelineEviction() {
            let t = Trial()
            t.start()
            t.still()
            t.log.observeNetwork(.cellular)
            t.log.observeNetwork(.wifi)
            t.log.record("Opening Glasses")
            t.log.record("Glasses first frame · 16 ms")
            t.log.record("Closed Glasses")
            for _ in 0..<510 { t.log.record("Mac online") }
            t.end()
            XCTAssertEqual(t.log.entries.count, 500)
            XCTAssertTrue(t.log.report.contains("Mixed cameras · Route changed"))
            XCTAssertTrue(t.log.report.contains("Earlier events omitted"))
            XCTAssertTrue(t.log.report.contains("Frame 40 ms"))
            XCTAssertFalse(t.log.report.contains("Eligible for comparison"))
        }

        @MainActor
        func testMatchedTrialsRequireTheSameSetupAndElapsedSeconds() {
            let t = Trial()
            t.start(); t.still(); t.end()
            t.start(.glasses); t.still(.glasses, origin: .glasses); t.end()
            t.start(path: .cellular); t.still(); t.end()
            t.start(); t.still(); t.end(seconds: 119)
            t.log.weakSignal = true
            t.start(); t.still(); t.end()
            t.log.weakSignal = false
            t.log.macAsleep = true
            t.start(); t.still(); t.end()
            t.log.macAsleep = false
            t.log.transport = .reconnect
            t.start(); t.still(); t.end()
            t.log.transport = .build
            t.log.firmware = "V132"
            t.start(); t.still(); t.end()
            XCTAssertFalse(t.log.report.contains("Matched runs"))
            t.start(); t.still(); t.end()
            XCTAssertTrue(t.log.report.contains("Matched runs · 2"))
            XCTAssertTrue(t.log.report.contains("Glasses · Wi-Fi"))
        }

        @MainActor
        func testFailuresUnknownPathsAndIncompleteResultsStayOutOfMedians() {
            let t = Trial()
            t.start(); t.still(); t.end()
            t.start(path: nil); t.still(); t.end()
            t.start(); t.still(result: nil); t.end()
            t.start(); t.still(origin: nil); t.end()
            t.start(); t.still(); t.end(.untested)
            t.start(); t.still(); t.end(.failed)
            t.start(); t.still(); t.log.record("Audio interrupted"); t.end()
            t.start(); t.still(); t.log.record("App backgrounded"); t.end()
            t.start(); t.still(); t.log.recordTaskEvent("Task submitted"); t.end()
            t.start(); t.still(); t.log.recordTaskEvent("Task failed"); t.end()
            let summary = t.log.report
            XCTAssertFalse(summary.contains("Matched runs"))
            XCTAssertTrue(summary.contains("Route unobserved"))
            XCTAssertTrue(summary.contains("Missing task result"))
            XCTAssertTrue(summary.contains("Unconfirmed image source"))
            XCTAssertTrue(summary.contains("Failed or interrupted 4"))
            XCTAssertTrue(summary.contains("Eligible 1 of 10"))
        }

        @MainActor
        func testVoiceStillMustBeRequestedAndSelectedDuringLive() throws {
            let t = Trial()
            t.log.mode = .voice
            for source in [LensSource.phone, .glasses] {
                for delayed in [false, true] {
                    t.start(source)
                    t.log.record("Still requested")
                    // A pending permission check can finish after Live connects.
                    let early = delayed ? t.log.beginLiveMeasurements() : nil
                    t.log.record("Closed " + source.rawValue)
                    t.log.record("Frame selected · " + source.rawValue)
                    let call = try XCTUnwrap(early ?? t.log.beginLiveMeasurements())
                    t.log.recordTaskEvent("Task submitted", source: source)
                    t.log.recordTaskEvent("Media payload · 321 B")
                    t.log.recordTaskEvent("Time to task result · 600 ms")
                    t.log.record("Time to live reply · 70 ms")
                    call.traffic(10)
                    call.finish(80)
                    t.end()
                    XCTAssertTrue(t.log.history[0].contains("No still captured during Live"))
                }
            }
            XCTAssertTrue(t.log.comparison.contains("Eligible 0 of 4"))
        }

        @MainActor
        func testVoiceStillNeedsAnActiveCallAndBothFinalMeasurements() throws {
            let t = Trial()
            t.log.mode = .voice
            t.start()
            t.still()
            let late = try XCTUnwrap(t.log.beginLiveMeasurements())
            late.traffic(10)
            t.log.record("Time to live reply · 70 ms")
            late.finish(80)
            t.end()
            XCTAssertTrue(t.log.report.contains("No still submitted during Live"))
            var calls = [LiveController.Measurements]()
            for _ in 0..<2 {
                t.start()
                let call = try XCTUnwrap(t.log.beginLiveMeasurements())
                t.still()
                t.log.record("Time to live reply · 351 ms")
                call.mediaStopped()
                t.end()
                calls.append(call)
            }
            for call in calls { call.finish(77) }
            XCTAssertFalse(t.log.report.contains("Matched runs"))
            calls[0].traffic(16)
            calls[1].traffic(60)
            XCTAssertTrue(t.log.report.contains("Matched runs · 2"))
            XCTAssertTrue(t.log.report.contains("Transcript 351 ms (n=2)"))
            XCTAssertFalse(t.log.report.contains("Matched runs · 3"))
        }

        @MainActor
        func testVideoNeedsAFreshSharedFrameAndCompletedCall() throws {
            let t = Trial()
            t.log.mode = .video
            for index in 0..<4 {
                t.start(.glasses)
                let call = try XCTUnwrap(t.log.beginLiveMeasurements())
                t.log.record("Live video started")
                if index > 0 { t.log.record("Shared video frame") }
                t.time += 4
                t.log.record("Time to live reply · 61 ms")
                t.log.record("Live video stopped")
                t.log.record("Closed Glasses")
                call.traffic(64)
                if index != 1 { call.finish(80) }
                t.end(seconds: 116)
                call.finish(80)
            }
            XCTAssertTrue(t.log.report.contains("No shared frame"))
            XCTAssertTrue(t.log.report.contains("trial ended during call"))
            XCTAssertTrue(t.log.report.contains("Matched runs · 2"))
            XCTAssertFalse(t.log.report.contains("Matched runs · 3"))
        }

        @MainActor
        func testLossAndRecoveryOrFailedAttemptExcludeAnOtherwiseClearResult() {
            let t = Trial()
            for event in ["Camera interrupted", "Call failed", "Mac unavailable"] {
                t.start()
                t.still(result: nil)
                t.log.record(event)
                t.log.record("Mac online")
                t.log.recordTaskEvent("Time to task result · 45 ms")
                t.end()
            }
            XCTAssertTrue(t.log.report.contains("Failed or interrupted 3"))
            XCTAssertFalse(t.log.report.contains("Matched runs"))
        }

        @MainActor
        func testQuestionBeforeVideoSharingDoesNotTimeASharedFrame() throws {
            let t = Trial()
            t.log.mode = .video
            t.start()
            let call = try XCTUnwrap(t.log.beginLiveMeasurements())
            t.time = 9
            let question = t.log.liveQuestion()
            t.time = 10
            t.log.record("Live video started")
            t.log.record("Shared video frame")
            t.time = 11
            t.log.recordLiveReply(to: question)
            t.time = 20
            t.log.record("Live video stopped")
            t.log.record("Closed iPhone")
            call.traffic(5)
            call.finish(20)
            t.end()
            XCTAssertTrue(t.log.report.contains("Time to live reply · 2000 ms"))
            XCTAssertTrue(t.log.report.contains("Missing Live reply"))
            XCTAssertFalse(t.log.report.contains("Eligible for comparison"))
        }

        @MainActor
        func testActiveCaptureAndPretrialCallsArePartialAndHistoryIsBounded() {
            let t = Trial()
            t.start(); t.still(); t.end()
            t.start(); t.still(); t.end()
            XCTAssertTrue(t.log.report.contains("Matched runs · 2"))
            t.log.liveState = { (true, false) }
            for _ in 0..<11 {
                t.start(); t.end()
                t.log.record("Closed iPhone")
            }
            XCTAssertEqual(t.log.history.count, 12)
            XCTAssertTrue(t.log.report.contains("Partial capture or call"))
            XCTAssertFalse(t.log.report.contains("Matched runs"))
        }
    }
#endif
