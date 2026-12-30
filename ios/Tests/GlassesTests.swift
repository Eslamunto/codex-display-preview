import CoreVideo
import UIKit
import XCTest

@testable import CodexDisplay

final class GlassesTests: XCTestCase {
    @MainActor
    func testFirmwareAcceptsReleaseNumbersAndRejectsPrivateText() {
        let log = FieldLog()
        for (input, expected) in [("130", "130"), ("V130", "130"), ("v130.2.1", "130.2.1"),
            ("V192.0.2.44", "Unrecorded"), ("private130", "Unrecorded"), ("130\n", "Unrecorded"),
            ("123456789", "Unrecorded"), ("", "Unrecorded")] {
            log.firmware = input
            log.start()
            log.stop()
            XCTAssertTrue(log.history.first?.contains("firmware \(expected)\n") == true)
        }
    }

    @MainActor
    func testPhoneBatteryRequiresValidUnpluggedReadings() {
        let log = FieldLog(pathMonitor: { nil }, notifications: NotificationCenter())
        var power: UIDevice.BatteryState = .unplugged
        var level: Float = 0
        log.phonePower = { power }
        log.phoneLevel = { level }
        func measure(_ first: UIDevice.BatteryState, _ last: UIDevice.BatteryState, _ expected: String,
                     from start: Float = 0.8, to end: Float = 0.77) {
            power = first
            level = start
            log.start()
            power = last
            level = end
            log.stop()
            XCTAssertTrue(log.history.first?.contains("Battery iPhone \(expected) · Glasses ") == true)
        }
        measure(.unplugged, .unplugged, "80% → 77%")
        measure(.unplugged, .unplugged, "100% → 0%", from: 1, to: 0)
        for state in [UIDevice.BatteryState.charging, .full] {
            measure(state, .unplugged, "Unavailable (external power)")
            measure(.unplugged, state, "Unavailable (external power)")
        }
        measure(.unknown, .unplugged, "Unavailable (power unknown)")
        measure(.unplugged, .unknown, "Unavailable (power unknown)")
        for invalid in [Float(-1), 1.01, .nan, .infinity] {
            measure(.unplugged, .unplugged, "Unavailable", from: invalid)
            measure(.unplugged, .unplugged, "Unavailable", to: invalid)
        }
    }

    @MainActor
    func testChargingDuringTrialDoesNotContaminateNextTrial() {
        let center = NotificationCenter()
        let log = FieldLog(pathMonitor: { nil }, notifications: center)
        var power: UIDevice.BatteryState = .unplugged
        var reads = 0
        var level: Float = 0.8
        log.phonePower = { reads += 1; return power }
        log.phoneLevel = { level }
        func change(_ value: UIDevice.BatteryState) {
            power = value
            center.post(name: UIDevice.batteryStateDidChangeNotification, object: nil)
        }
        log.start()
        change(.charging)
        change(.unplugged)
        level = 0.78
        log.stop()
        XCTAssertTrue(log.report.contains("Battery iPhone Unavailable (external power)"))
        let finishedReads = reads
        change(.full)
        change(.unplugged)
        XCTAssertEqual(reads, finishedReads)
        log.start()
        level = 0.76
        log.stop()
        XCTAssertTrue(log.history.first?.contains("Battery iPhone 78% → 76%") == true)
        XCTAssertTrue(log.history.last?.contains("Battery iPhone Unavailable (external power)") == true)
    }

    @MainActor
    func testGlassesBatteryRequiresOneContinuousConnection() {
        let log = FieldLog()
        let connection = UUID()
        typealias Sample = FieldLog.GlassesBattery
        let start = Sample(connection: connection, percent: 80)
        let end = Sample(connection: connection, percent: 79)
        func measure(_ first: Sample?, _ last: Sample?, _ expected: String) {
            log.glassesBattery = { first }
            log.start()
            log.glassesBattery = { last }
            log.stop()
            let report = log.history.first ?? ""
            XCTAssertTrue(report.contains("Battery iPhone "))
            XCTAssertTrue(report.contains("Glasses \(expected) ·"))
            XCTAssertFalse(report.contains(connection.uuidString))
        }
        measure(start, end, "80% → 79%")
        measure(start, Sample(connection: UUID(), percent: 75), "Unavailable")
        measure(nil, end, "Unavailable")
        measure(start, nil, "Unavailable")
        measure(Sample(connection: connection, percent: -1), end, "Unavailable")
        measure(start, Sample(connection: connection, percent: 101), "Unavailable")
    }

    @MainActor
    func testCompletedTrialExportExcludesDeviceDiagnostics() throws {
        let configuration = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "MWDAT") as? [String: Any])
        let analytics = try XCTUnwrap(configuration["Analytics"] as? [String: Any])
        XCTAssertEqual(analytics["OptOut"] as? Bool, true)

        let log = FieldLog()
        let identifier = UUID()
        let diagnostic = "deviceId=\(identifier.uuidString)"
        log.glassesBattery = { .init(connection: identifier, percent: 85) }
        for input in [identifier.uuidString, diagnostic] {
            log.firmware = input
            log.start()
            log.record("Opening Glasses")
            log.record(diagnostic)
            log.record("Glasses disconnected\n\(diagnostic)")
            log.record("Glasses first frame · \(input) ms")
            log.record("Glasses first frame · 24 ms")
            log.stop()
            XCTAssertFalse(log.entries.contains { $0.label.contains(identifier.uuidString) })
        }
        XCTAssertEqual(log.history.count, 2)
        for trial in log.history {
            XCTAssertTrue(trial.contains("firmware Unrecorded"))
            XCTAssertTrue(trial.contains("Glasses first frame · 24 ms"))
            XCTAssertTrue(trial.contains("Glasses 85% → 85%"))
            XCTAssertFalse(trial.contains("deviceId"))
        }
        XCTAssertFalse(log.report.localizedCaseInsensitiveContains(identifier.uuidString))
        log.clear()
        XCTAssertTrue(log.firmware.isEmpty)
        XCTAssertTrue(log.entries.isEmpty)
        XCTAssertTrue(log.report.isEmpty)
    }

    @MainActor
    func testReportRejectsPrivateContentAndClearsHistory() async {
        let log = FieldLog()
        log.firmware = "private.example"
        log.monitor(address: URL(string: "https://private.example"), session: URLSession(configuration: .ephemeral))
        log.record("Task failed")
        log.start()
        log.record("Opening Glasses")
        log.record("Glasses first frame · 174 ms")
        log.record("Time to live reply · 651 ms")
        log.record("Time to spoken reply · 821 ms")
        log.record("Media payload · 127 B")
        log.record("Media payload · 53 B")
        log.record("Media payload · inf B")
        log.beginLiveMeasurements()?.finish(12)
        log.record("Task submitted · password")
        log.record("iPhone first frame · https://private.example ms")
        log.record("Live usage · 12 s\nsecret")
        log.record("Glasses disconnected")
        log.stop()
        XCTAssertEqual(log.history.count, 1)
        XCTAssertEqual(log.bytes, 180)
        XCTAssertTrue(log.report.contains("Glasses first frame · 174 ms"))
        XCTAssertTrue(log.report.contains("Time to live reply · 651 ms"))
        XCTAssertTrue(log.report.contains("Time to spoken reply · 821 ms"))
        XCTAssertTrue(log.report.contains("Live usage 12.00 s"))
        XCTAssertTrue(log.report.contains("Glasses disconnected"))
        for raw in ["private.example", "password", "secret", "Task failed", "https://", "Probe from"] {
            XCTAssertFalse(log.report.contains(raw))
        }
        log.clear()
        XCTAssertTrue(log.entries.isEmpty)
        XCTAssertTrue(log.report.isEmpty)
        log.monitor(address: nil, session: nil)
    }

    @MainActor
    func testLateTrafficAndUnavailableReceiptsNeverMoveBetweenTrials() throws {
        let log = FieldLog()
        XCTAssertNil(log.beginLiveMeasurements())
        log.start()
        let first = try XCTUnwrap(log.beginLiveMeasurements())
        first.traffic(10)
        first.mediaStopped()
        log.stop()
        log.start()
        first.traffic(27)
        first.finish(nil)
        XCTAssertEqual(log.bytes, 0)
        let second = try XCTUnwrap(log.beginLiveMeasurements())
        second.traffic(1)
        second.mediaStopped()
        log.stop()
        XCTAssertTrue(log.history[1].contains("RTP 37 B"))
        XCTAssertTrue(log.history[1].contains("final usage unavailable"))
        XCTAssertTrue(log.history[0].contains("RTP 1 B"))
        XCTAssertTrue(log.history[0].contains("final usage pending"))
        log.clear()
        second.finish(10)
        second.traffic(50)
        XCTAssertTrue(log.report.isEmpty)
        XCTAssertEqual(log.bytes, 0)
    }

    @MainActor
    func testTrialEndingDuringAnActiveCallDoesNotKeepMeasuring() throws {
        let log = FieldLog()
        log.start()
        let call = try XCTUnwrap(log.beginLiveMeasurements())
        call.traffic(7)
        log.stop()
        let partial = log.report
        call.traffic(93)
        call.mediaStopped()
        call.finish(30)
        XCTAssertEqual(log.report, partial)
        XCTAssertTrue(partial.contains("RTP 7 B"))
        XCTAssertTrue(partial.contains("trial ended during call"))
        XCTAssertFalse(partial.contains("usage pending"))
    }

    @MainActor
    func testTrialHistoryStaysBoundedAndExcludesNetworkAddresses() async {
        let log = FieldLog()
        log.firmware = "192.0.2.44"
        for trial in 1...13 {
            log.start()
            log.record("Time to task result · \(trial) ms")
            log.stop()
        }
        XCTAssertEqual(log.history.count, 12)
        XCTAssertTrue(log.report.contains("Time to task result · 13 ms"))
        XCTAssertFalse(log.report.contains("Time to task result · 1 ms"))
        XCTAssertFalse(log.report.contains(log.firmware))
        XCTAssertTrue(log.report.contains("No confirmed Live usage"))
    }

    #if targetEnvironment(simulator)
        @MainActor
        func testGuidedAndViewfinderFailuresCountOncePerAttempt() async throws {
            let studio = Studio()
            let glasses = studio.glasses
            addTeardownBlock { await glasses.removeMock() }
            await glasses.enableMock()
            glasses.mockPermission(granted: false)
            defer { glasses.mockPermission(granted: true) }
            for guided in [true, false] {
                studio.log.start()
                if guided {
                    // The guided check starts DAT while the main viewfinder is inactive.
                    await glasses.startCamera()
                    XCTAssertNil(studio.finder.problem)
                } else {
                    studio.finder.select(.glasses)
                    await studio.finder.start()
                    XCTAssertNotNil(studio.finder.problem)
                }
                studio.log.stop()
                XCTAssertFalse(glasses.cameraInUse || studio.finder.active)
                XCTAssertTrue(glasses.connected)
                let events = studio.log.entries.map(\.label)
                for label in ["Opening Glasses", "Camera interrupted", "Closed Glasses"] {
                    XCTAssertEqual(events.filter { $0 == label }.count, 1, "Guided check: \(guided), \(label)")
                }
                XCTAssertTrue(studio.log.history[0].contains("Failed or interrupted"))
            }
            XCTAssertTrue(studio.log.comparison.contains("Failed or interrupted 2"))
        }

        @MainActor
        func testMockBatteryFollowsDATWithoutCapture() async throws {
            let studio = Studio()
            let glasses = studio.glasses
            addTeardownBlock { await glasses.removeMock() }
            await glasses.enableMock()
            glasses.mockBattery(80)
            try await waitUntil { glasses.batterySample?.percent == 80 }
            studio.log.start()
            glasses.mockBattery(77)
            try await waitUntil { glasses.batterySample?.percent == 77 }
            studio.log.stop()
            XCTAssertTrue(studio.log.report.contains("Glasses 80% → 77%"))
            studio.log.start()
            glasses.mockPower(false)
            try await waitUntil { !glasses.connected }
            glasses.mockPower(true)
            try await waitUntil { glasses.connected }
            glasses.mockBattery(76)
            try await waitUntil { glasses.batterySample?.percent == 76 }
            studio.log.stop()
            XCTAssertTrue(studio.log.report.contains("Glasses Unavailable"))
            XCTAssertFalse(glasses.cameraInUse || glasses.displayActive)
        }

        #if DEBUG
            @MainActor
            private final class Probe: TrialHeadset {
                var active = false
                var signal = true
                var speaking = false
                var finished = false
                var played = false
                var stopped = false
                func prepare() async throws {}
                func listen() throws { active = true }
                func play() {
                    played = true
                    speaking = true
                }
                func stop() {
                    stopped = true
                    active = false
                    speaking = false
                }
            }

            @MainActor
            func testCombinedTrialRequiresOverlapAndWearerConfirmation() async throws {
                let glasses = GlassesController()
                let trial = GlassesTrial()
                let audio = Probe()
                defer { trial.stop() }
                addTeardownBlock { await glasses.removeMock() }
                await glasses.enableMock()
                trial.confirm()
                XCTAssertEqual(trial.step, .idle)
                trial.start(glasses, audio: audio)
                guard trial.step == .preparing else { return XCTFail("Test never started") }
                try await waitUntil { audio.played }
                XCTAssertTrue(glasses.streaming && glasses.displayActive && audio.active)
                trial.confirm()
                XCTAssertEqual(trial.step, .cue)
                try await Task.sleep(for: .milliseconds(650))
                audio.speaking = false
                audio.finished = true
                try await waitUntil { trial.step == .confirm }
                XCTAssertTrue(audio.stopped)
                XCTAssertFalse(glasses.cameraInUse || glasses.displayActive)
                XCTAssertNil(glasses.onFrame)
                trial.confirm()
                XCTAssertEqual(trial.step, .confirmed)
            }

            @MainActor
            func testCombinedTrialStopsOnLostRouteWithoutPlaybackOrRestart() async throws {
                let glasses = GlassesController()
                let trial = GlassesTrial()
                let audio = Probe()
                audio.signal = false
                defer { trial.stop() }
                addTeardownBlock { await glasses.removeMock() }
                await glasses.enableMock()
                trial.start(glasses, audio: audio)
                guard trial.step == .preparing else { return XCTFail("Test never started") }
                try await waitUntil { trial.step == .listening }
                audio.active = false
                try await waitUntil { trial.step == .headset }
                audio.signal = true
                trial.confirm()
                XCTAssertEqual(trial.step, .headset)
                XCTAssertTrue(audio.stopped)
                XCTAssertFalse(audio.played || glasses.cameraInUse || glasses.displayActive)
                XCTAssertNil(glasses.onFrame)
            }

            @MainActor
            func testCombinedTrialCancelsBeforeStartingSensors() async throws {
                let trial = GlassesTrial()
                let audio = Probe()
                let glasses = GlassesController()
                trial.start(glasses, audio: audio)
                trial.stop()
                await Task.yield()
                XCTAssertEqual(trial.step, .stopped)
                XCTAssertTrue(audio.stopped)
                XCTAssertFalse(audio.played || audio.active || glasses.cameraInUse)
                XCTAssertNil(glasses.onFrame)
            }
        #endif

        @MainActor
        func testUnrecognizedMetaCallbackIsReportedWithoutItsContent() async throws {
            let glasses = GlassesController()
            let unrelated = try XCTUnwrap(URL(string: "codexdisplay://pair?code=private-test-value"))
            await glasses.handleURL(unrelated)
            XCTAssertNil(glasses.registrationFailure)
            let callback = try XCTUnwrap(URL(string: "codexdisplay://?metaWearablesAction=private-test-value"))
            await glasses.handleURL(callback)
            XCTAssertNotNil(glasses.registrationFailure)
            XCTAssertFalse(glasses.status.contains("private-test-value"))
            XCTAssertFalse(glasses.cameraInUse)
        }

        @MainActor
        private func waitUntil(_ check: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
            for _ in 0..<200 {
                if check() { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTFail("Timed out waiting for DAT state", file: file, line: line)
        }

        @MainActor
        private func revokeBeforeAction(share: Bool) async throws {
            let glasses = GlassesController()
            addTeardownBlock { await glasses.removeMock() }
            await glasses.enableMock()
            let finder = Viewfinder(glasses: glasses)
            finder.select(.glasses)
            defer {
                finder.stop()
                glasses.mockPermission(granted: true)
            }
            await finder.start()
            try await waitUntil { finder.image != nil }
            var sent = false
            finder.onVideo = { if $0 { sent = true } }
            glasses.mockPermission(granted: false)
            if share { await finder.startSharing().value } else { await finder.take().value }
            XCTAssertFalse(sent || finder.active || finder.sharing || glasses.streaming || glasses.cameraInUse)
            XCTAssertNil(finder.image)
            XCTAssertNil(finder.snapshot)
            XCTAssertNil(finder.origin)
            XCTAssertTrue(finder.problem?.contains("iPhone") == true)
        }

        @MainActor
        func testCannotTakeGlassesPreviewAfterPermissionLoss() async throws {
            try await revokeBeforeAction(share: false)
        }

        @MainActor
        func testCannotShareGlassesPreviewAfterPermissionLoss() async throws {
            try await revokeBeforeAction(share: true)
        }

        @MainActor
        func testMockGlassesCaptureLensPermissionAndReconnect() async throws {
            let glasses = GlassesController()
            addTeardownBlock { await glasses.removeMock() }
            await glasses.enableMock()
            XCTAssertTrue(glasses.registered, glasses.status)
            XCTAssertTrue(glasses.connected, glasses.status)
            XCTAssertNotNil(glasses.mockDisplay)
            var frames = 0
            var interruptions = 0
            glasses.onFrame = { frame in
                if frames == 0 {
                    XCTAssertEqual(CVPixelBufferGetWidth(frame.pixels), 720)
                    XCTAssertEqual(CVPixelBufferGetHeight(frame.pixels), 1280)
                }
                frames += 1
            }
            glasses.onDisconnect = { _ in interruptions += 1 }
            await glasses.startCamera()
            try await waitUntil { frames >= 2 }
            XCTAssertNotNil(glasses.firstFrameMS)
            await glasses.show(title: "Checking", text: String(repeating: "Long answer. ", count: 40))
            try await waitUntil { glasses.displayActive && glasses.streaming }
            glasses.stopCamera()
            let stopped = frames
            await glasses.show(title: "Done", text: "Pack a rain jacket.")
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertEqual(frames, stopped, "A cancelled generation leaked frames.")
            XCTAssertTrue(glasses.displayActive)
            glasses.stopAll()
            XCTAssertFalse(glasses.displayActive)
            try await Task.sleep(for: .milliseconds(250))

            glasses.mockPermission(granted: false)
            await glasses.startCamera()
            XCTAssertFalse(glasses.streaming)
            XCTAssertEqual(interruptions, 1)
            XCTAssertEqual(frames, stopped)
            glasses.mockPermission(granted: true)
            await glasses.startCamera()
            try await waitUntil { glasses.streaming && frames > stopped }
            glasses.mockPower(false)
            try await waitUntil { !glasses.connected && !glasses.streaming }
            XCTAssertEqual(interruptions, 2)
            let disconnected = frames
            glasses.mockPower(true)
            try await waitUntil { glasses.connected }
            try await Task.sleep(for: .milliseconds(350))
            XCTAssertEqual(frames, disconnected, "A reconnect must not resume capture.")
            XCTAssertFalse(glasses.streaming)
        }

        @MainActor
        func testDisconnectClearsSelectedGlassesFrameAfterCameraRelease() async throws {
            let glasses = GlassesController()
            let finder = Viewfinder(glasses: glasses)
            addTeardownBlock { await glasses.removeMock() }
            await glasses.enableMock()
            finder.select(.glasses)
            await finder.start()
            try await waitUntil { finder.image != nil }
            await finder.take().value
            XCTAssertNotNil(finder.snapshot)
            XCTAssertEqual(finder.origin, "Glasses")
            XCTAssertFalse(finder.active || glasses.cameraInUse || glasses.displayActive)

            var disconnects = 0
            finder.onBreak = { if case .connection = $0 { disconnects += 1 } }
            glasses.mockPower(false)
            try await waitUntil { !glasses.connected }
            XCTAssertNil(finder.snapshot)
            XCTAssertNil(finder.origin)
            XCTAssertNotNil(finder.problem)
            glasses.mockPower(true)
            try await waitUntil { glasses.connected }
            XCTAssertEqual(disconnects, 1)
            XCTAssertFalse(finder.active || finder.sharing || glasses.streaming)
            XCTAssertNil(finder.image)
            XCTAssertNil(finder.snapshot)
        }

        @MainActor
        func testDisconnectKeepsImportedPhotoRegardlessOfCameraSelection() async throws {
            let glasses = GlassesController()
            let finder = Viewfinder(glasses: glasses)
            addTeardownBlock { await glasses.removeMock() }
            await glasses.enableMock()
            let photo = UIImage()
            for source in LensSource.allCases {
                finder.select(source)
                finder.attach(photo)
                glasses.mockPower(false)
                try await waitUntil { !glasses.connected }
                glasses.mockPower(true)
                try await waitUntil { glasses.connected }
                XCTAssertTrue(finder.snapshot === photo)
                XCTAssertEqual(finder.origin, "Photo")
                XCTAssertFalse(finder.active || finder.sharing)
            }
        }

        @MainActor
        func testStudioGlassesFrameToOfflineOCRSourceSwitchAndPrivacy() async throws {
            let studio = Studio()
            let finder = studio.finder
            let glasses = studio.glasses
            addTeardownBlock { await glasses.removeMock() }
            await glasses.enableMock()
            XCTAssertTrue(glasses.connected, glasses.status)
            studio.log.start()
            finder.select(.glasses)
            await finder.start()
            try await waitUntil { finder.image != nil }
            XCTAssertTrue(finder.active)
            XCTAssertFalse(finder.sharing)
            XCTAssertNil(finder.snapshot)
            let preview = try XCTUnwrap(finder.image)
            await finder.take().value
            XCTAssertTrue(finder.snapshot === preview)
            XCTAssertEqual(finder.origin, "Glasses")
            XCTAssertFalse(finder.active)
            XCTAssertFalse(glasses.streaming)
            XCTAssertNil(finder.image)

            // Run Apple Vision against the frame that just came through DAT.
            await studio.readText()
            let words = try XCTUnwrap(studio.onDeviceText, studio.alert ?? "No OCR result")
            for term in ["Sunday", "water", "map", "jacket"] {
                XCTAssertTrue(words.localizedCaseInsensitiveContains(term), words)
            }
            XCTAssertFalse(studio.reading)
            XCTAssertFalse(studio.calling)
            studio.onDeviceText = nil

            finder.select(.phone)
            XCTAssertEqual(finder.source, .phone)
            XCTAssertNil(finder.snapshot)
            XCTAssertNil(finder.origin)
            XCTAssertNil(finder.image)
            await finder.take().value
            XCTAssertNotNil(finder.problem)
            XCTAssertNil(finder.snapshot)

            // Take the first available frame after switching back. It must belong
            // to a new stream, even though both streams show the same test card.
            finder.select(.glasses)
            await finder.start()
            try await waitUntil { finder.image != nil }
            await finder.take().value
            XCTAssertNotNil(finder.snapshot)
            XCTAssertFalse(finder.snapshot === preview)
            XCTAssertEqual(finder.origin, "Glasses")
            XCTAssertNil(finder.problem)

            await finder.start()
            try await waitUntil { finder.image != nil }
            finder.select(.phone)
            try await Task.sleep(for: .milliseconds(350))
            XCTAssertEqual(finder.source, .phone)
            XCTAssertFalse(finder.active)
            XCTAssertFalse(glasses.streaming)
            XCTAssertNil(finder.image, "A late DAT callback reached the phone viewfinder.")
            XCTAssertNil(finder.snapshot)

            finder.select(.glasses)
            await finder.start()
            try await waitUntil { finder.image != nil }
            studio.goPrivate()
            try await Task.sleep(for: .milliseconds(350))
            XCTAssertFalse(glasses.streaming)
            XCTAssertFalse(glasses.displayActive)
            XCTAssertFalse(finder.active)
            XCTAssertFalse(finder.sharing)
            XCTAssertNil(finder.image)
            XCTAssertNil(finder.snapshot)
            XCTAssertNil(finder.origin)
            await finder.take().value
            XCTAssertNil(finder.snapshot)
            studio.log.stop()
            XCTAssertTrue(studio.log.report.contains("Frame selected · Glasses"))
            XCTAssertTrue(studio.log.report.contains("App backgrounded"))
            XCTAssertFalse(studio.log.report.localizedCaseInsensitiveContains("jacket"))
        }
    #endif
}
