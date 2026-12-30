#if DEBUG
    import XCTest
    @testable import CodexDisplay

    /// Drive only the field log's callbacks. No audio device or WebRTC session is opened.
    final class FieldMediaTests: XCTestCase {
        @MainActor
        func testPlainTrialReportsNeitherImagesNorRTP() {
            let log = FieldLog()
            log.start()
            log.stop()
            XCTAssertTrue(log.report.contains("Prepared images none"))
            XCTAssertTrue(log.report.contains("RTP not used"))
        }

        @MainActor
        func testPreparedImageAndLateRTPStaySeparateInOriginalTrial() throws {
            let log = FieldLog()
            defer { log.stop() }
            log.start()
            let call = try XCTUnwrap(log.beginLiveMeasurements())
            log.recordTaskEvent("Task submitted")
            log.recordTaskEvent("Media payload · 127 B")
            call.traffic(12)
            call.mediaStopped()
            log.stop()
            XCTAssertTrue(log.report.contains("Prepared images 127 B"))
            XCTAssertTrue(log.report.contains("RTP 12 B"))
            XCTAssertTrue(log.report.contains("final usage pending"))

            log.start()
            // The final peer statistics can arrive after both the receipt and a new trial.
            call.finish(10)
            call.traffic(35)
            log.stop()
            let original = try XCTUnwrap(log.history.last)
            XCTAssertTrue(original.contains("Prepared images 127 B"))
            XCTAssertTrue(original.contains("RTP 47 B"))
            XCTAssertFalse(original.contains("usage pending"))
            let latest = try XCTUnwrap(log.history.first)
            XCTAssertTrue(latest.contains("Prepared images none"))
            XCTAssertTrue(latest.contains("RTP not used"))
        }

        @MainActor
        func testMissingRTPSampleIsUnavailableEvenWithUsageReceipt() throws {
            let log = FieldLog()
            defer { log.stop() }
            log.start()
            let call = try XCTUnwrap(log.beginLiveMeasurements())
            call.mediaStopped()
            call.finish(10)
            log.stop()
            XCTAssertTrue(log.report.contains("RTP unavailable"))
            XCTAssertFalse(log.report.contains("RTP 0 B"))
            XCTAssertTrue(log.report.contains("Live usage 10.00 s"))
        }

        @MainActor
        func testExplicitZeroRTPRemainsMeasuredWithoutUsageReceipt() throws {
            let log = FieldLog()
            defer { log.stop() }
            log.start()
            let call = try XCTUnwrap(log.beginLiveMeasurements())
            call.traffic(0)
            call.mediaStopped()
            log.stop()
            XCTAssertTrue(log.report.contains("final usage pending"))
            call.finish(nil)
            XCTAssertTrue(log.report.contains("RTP 0 B"))
            XCTAssertTrue(log.report.contains("final usage unavailable"))
            XCTAssertFalse(log.report.contains("usage pending"))
        }

        @MainActor
        func testEndingDuringCallRejectsLateTrafficAndReceipt() throws {
            let log = FieldLog()
            defer { log.stop() }
            log.start()
            let call = try XCTUnwrap(log.beginLiveMeasurements())
            call.traffic(12)
            log.stop()
            let partial = log.report
            XCTAssertTrue(partial.contains("RTP 12 B"))
            XCTAssertTrue(partial.contains("trial ended during call"))
            call.traffic(35)
            call.mediaStopped()
            call.finish(10)
            XCTAssertEqual(log.report, partial)
        }

        @MainActor
        func testMissingSampleAndDuplicateReceiptCannotHideAnActiveCall() throws {
            let log = FieldLog(pathMonitor: { nil })
            log.start()
            let first = try XCTUnwrap(log.beginLiveMeasurements())
            first.mediaStopped()
            let second = try XCTUnwrap(log.beginLiveMeasurements())
            second.traffic(10)
            second.traffic(5)
            first.finish(3)
            first.finish(30)
            log.stop()
            XCTAssertTrue(log.report.contains("RTP 15 B (partial)"))
            XCTAssertTrue(log.report.contains("Live usage 3.00 s"))
            XCTAssertTrue(log.report.contains("trial ended during call"))
            XCTAssertFalse(log.report.contains("est. $"))
        }

        @MainActor
        func testClearingPendingReportDiscardsLateMediaUpdates() throws {
            let log = FieldLog()
            defer { log.stop() }
            log.start()
            let call = try XCTUnwrap(log.beginLiveMeasurements())
            call.mediaStopped()
            log.stop()
            XCTAssertTrue(log.report.contains("final usage pending"))
            log.clear()
            call.traffic(35)
            call.finish(10)
            XCTAssertTrue(log.history.isEmpty)
            XCTAssertTrue(log.report.isEmpty)
            XCTAssertEqual(log.bytes, 0)
        }
    }
#endif
