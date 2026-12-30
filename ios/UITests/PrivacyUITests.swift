import XCTest

final class PrivacyUITests: XCTestCase {
    @MainActor
    func testTwoMinuteTrialEndsOnHomeAndCanBeRatedWithCameraOff() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        assertCameraOff(app)
        openFieldTests(app)
        let timer = app.switches["trialTimer"].firstMatch
        XCTAssertTrue(timer.waitForExistence(timeout: 5))
        XCTAssertEqual(timer.value as? String, "0")
        timer.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(timer.value as? String, "1")
        let start = app.buttons["Start trial"]
        if !start.isHittable { app.swipeUp() }
        let began = ProcessInfo.processInfo.systemUptime
        start.tap()
        XCTAssertTrue(app.staticTexts["trialRemaining"].waitForExistence(timeout: 6))
        closeFieldTests(app)
        XCTAssertTrue(app.staticTexts["trialCountdown"].waitForExistence(timeout: 6))
        assertCameraOff(app)
        XCTAssertTrue(app.staticTexts["trialFinished"].waitForExistence(timeout: 135))
        XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime - began, 120)
        XCTAssertFalse(app.staticTexts["trialCountdown"].exists)
        assertCameraOff(app)
        openFieldTests(app)
        let rating = app.buttons["lastTrialOutcome"].firstMatch
        XCTAssertTrue(rating.waitForExistence(timeout: 6))
        rating.tap()
        app.buttons["Hard to read"].tap()
        // The menu button can expose an empty value. Verify the actual report.
        let report = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "Snapshots · 120 s · Hard to read")).firstMatch
        for _ in 0..<3 where !report.exists { app.swipeUp() }
        XCTAssertTrue(report.waitForExistence(timeout: 5))
        closeFieldTests(app)
        XCTAssertTrue(app.staticTexts["trialFinished"].waitForNonExistence(timeout: 5))
        assertCameraOff(app)
    }

    @MainActor
    func testDeferReconnectPersistsUntilChangedAndStillAllowsManualUse() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-glassesSetUp", "YES"]
        let reconnect = app.switches["autoConnectGlasses"].firstMatch
        let connect = app.buttons["connectPairedGlasses"]
        func openSettings() {
            app.launch()
            assertCameraOff(app)
            app.buttons["settings"].tap()
            XCTAssertTrue(reconnect.waitForExistence(timeout: 5))
            for _ in 0..<2 where !reconnect.isHittable { app.swipeUp() }
        }
        func toggle(_ expected: String) {
            // SwiftUI exposes the whole row, including its inert label, as a switch.
            reconnect.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", expected), object: reconnect)
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 4), .completed)
        }
        openSettings()
        if reconnect.value as? String == "1" { toggle("0") }
        XCTAssertEqual(reconnect.value as? String, "0")
        app.terminate()
        openSettings()
        XCTAssertEqual(reconnect.value as? String, "0")
        XCTAssertTrue(connect.exists)
        connect.tap()
        XCTAssertTrue(connect.waitForNonExistence(timeout: 5))
        XCTAssertEqual(reconnect.value as? String, "0")
        toggle("1")
        app.buttons["Done"].tap()
        assertCameraOff(app)
        app.terminate()
        openSettings()
        XCTAssertEqual(reconnect.value as? String, "1")
        XCTAssertFalse(connect.exists)
    }

    @MainActor
    func testPrivacyExplainsSharingAndTheSeparateSDKCache() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        assertCameraOff(app)
        app.buttons["settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        let privacy = app.buttons["Data and privacy"]
        for _ in 0..<4 where !privacy.isHittable { app.swipeUp() }
        privacy.tap()
        XCTAssertTrue(app.navigationBars["Data and privacy"].waitForExistence(timeout: 5))
        let reports = app.staticTexts["reportPrivacy"]
        let diagnostics = app.staticTexts["datPrivacy"]
        for _ in 0..<3 where !reports.isHittable { app.swipeUp() }
        XCTAssertTrue(reports.exists)
        XCTAssertTrue(reports.label.contains("Sharing keeps the reports in memory"))
        XCTAssertTrue(reports.label.contains("Clear reports"))
        for _ in 0..<3 where !diagnostics.isHittable { app.swipeUp() }
        XCTAssertTrue(diagnostics.exists)
        XCTAssertTrue(diagnostics.label.contains("analytics and crash reporting"))
        XCTAssertTrue(diagnostics.label.contains("separate"))
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'until you share it'")).firstMatch.exists)
    }

    @MainActor
    func testGlassesPrivacyOnBackgroundAndRelaunch() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--mock-glasses"]
        app.launch()
        assertCameraOff(app)
        let prompt = app.descendants(matching: .any).matching(identifier: "prompt").firstMatch
        let mode = app.buttons["mode"]
        XCTAssertTrue(prompt.exists)
        let emptyValue = prompt.value as? String

        openFieldTests(app)
        app.buttons["Start trial"].tap()
        XCTAssertTrue(app.buttons["Finish trial"].waitForExistence(timeout: 5))
        closeFieldTests(app)

        app.buttons["source.Glasses"].tap()
        startPreview(app)
        backgroundAndReturn(app)
        assertCameraOff(app)
        XCTAssertTrue(app.buttons["source.Glasses"].isSelected)

        // Capture a new frame by hand. The app must never restart capture by itself.
        startPreview(app)
        app.buttons["capture"].tap()
        XCTAssertTrue(app.staticTexts["SELECTED FRAME"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["readOffline"].exists)
        XCTAssertFalse(app.staticTexts["LOCAL PREVIEW"].exists)
        XCTAssertFalse(app.staticTexts["SHARING LIVE"].exists)
        if !mode.isHittable { app.swipeUp() }
        mode.tap()
        app.buttons["Draft a file"].tap()
        XCTAssertTrue(mode.label.contains("Draft file"))
        prompt.tap()
        let marker = "Private97531"
        prompt.typeText(marker)
        XCTAssertEqual(prompt.value as? String, marker)
        backgroundAndReturn(app)
        assertCameraOff(app)
        XCTAssertEqual(prompt.value as? String, emptyValue)
        XCTAssertTrue(mode.label.contains("Ask only"))

        // An opt-in trial survives a background transition, without draft text.
        openFieldTests(app)
        let background = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS 'App backgrounded'")).firstMatch
        XCTAssertTrue(background.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", marker)).firstMatch.exists)
        app.buttons["Finish trial"].tap()
        XCTAssertTrue(app.buttons["Start trial"].waitForExistence(timeout: 5))
        app.swipeUp()
        XCTAssertTrue(app.buttons["Clear reports"].waitForExistence(timeout: 5))
        closeFieldTests(app)

        // Terminate with the glasses streaming and a report in memory.
        startPreview(app)
        app.terminate()
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 5))
        app.launch()
        assertCameraOff(app)
        XCTAssertEqual(prompt.value as? String, emptyValue)
        XCTAssertTrue(mode.label.contains("Ask only"))
        openFieldTests(app)
        XCTAssertTrue(app.buttons["Start trial"].exists)
        app.swipeUp()
        XCTAssertFalse(app.buttons["Finish trial"].exists)
        XCTAssertFalse(app.buttons["Clear reports"].exists)
        XCTAssertFalse(app.buttons["Share completed trials"].exists)
    }

    @MainActor private func openFieldTests(_ app: XCUIApplication) {
        app.buttons["settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        let tests = app.buttons["fieldTests"]
        for _ in 0..<3 where !tests.isHittable { app.swipeUp() }
        tests.tap()
        XCTAssertTrue(app.navigationBars["Field tests"].waitForExistence(timeout: 5))
    }

    @MainActor private func closeFieldTests(_ app: XCUIApplication) {
        app.navigationBars["Field tests"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["settings"].waitForExistence(timeout: 5))
    }

    @MainActor private func startPreview(_ app: XCUIApplication) {
        let camera = app.buttons["camera"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS 'Open camera'"), object: camera)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 12), .completed)
        camera.tap()
        let capture = app.buttons["capture"]
        XCTAssertTrue(capture.waitForExistence(timeout: 8))
        let preview = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: capture)
        XCTAssertEqual(XCTWaiter.wait(for: [preview], timeout: 12), .completed)
        XCTAssertTrue(app.staticTexts["LOCAL PREVIEW"].exists)
        XCTAssertFalse(app.staticTexts["SHARING LIVE"].exists)
    }

    @MainActor private func backgroundAndReturn(_ app: XCUIApplication) {
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5) || app.state == .runningBackgroundSuspended)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
    }

    @MainActor private func assertCameraOff(_ app: XCUIApplication) {
        XCTAssertTrue(app.buttons["settings"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["CAMERA OFF"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["camera"].exists)
        XCTAssertFalse(app.buttons["capture"].exists)
        XCTAssertFalse(app.buttons["readOffline"].exists)
        XCTAssertFalse(app.staticTexts["LOCAL PREVIEW"].exists)
        XCTAssertFalse(app.staticTexts["SELECTED FRAME"].exists)
        XCTAssertFalse(app.staticTexts["SHARING LIVE"].exists)
    }
}
