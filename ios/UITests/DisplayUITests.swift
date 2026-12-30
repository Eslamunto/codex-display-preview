import XCTest

final class DisplayUITests: XCTestCase {
    #if targetEnvironment(simulator)
        @MainActor
        func testThreadsRequireSeparatePairingAndLeaveCameraOff() {
            continueAfterFailure = false
            let app = XCUIApplication()
            app.launch()
            XCTAssertTrue(app.buttons["macThreads"].waitForExistence(timeout: 8))
            app.buttons["macThreads"].tap()
            XCTAssertTrue(app.buttons["Pair Threads"].waitForExistence(timeout: 4))
            XCTAssertFalse(app.buttons["Pair Threads"].isEnabled)
            app.buttons["Voice Replies"].tap()
            XCTAssertTrue(app.buttons["Pair Voice Replies"].waitForExistence(timeout: 4))
            XCTAssertFalse(app.buttons["Pair Voice Replies"].isEnabled)
            app.buttons["Done"].tap()
            XCTAssertTrue(app.staticTexts["CAMERA OFF"].waitForExistence(timeout: 4))
        }

        @MainActor
        func testCombinedCheckRequiresSeparateConsentAndNeverUsesSimulatorAudio() {
            continueAfterFailure = false
            let app = XCUIApplication()
            app.launchArguments = ["--mock-glasses", "--check-glasses"]
            app.launch()
            let send = app.buttons["sendLensCard"]
            XCTAssertTrue(send.waitForExistence(timeout: 10))
            send.tap()
            let seen = app.buttons["confirmLens"]
            XCTAssertTrue(seen.waitForExistence(timeout: 20))
            seen.tap()
            let combined = app.buttons["checkTogether"]
            XCTAssertTrue(combined.waitForExistence(timeout: 4))
            if !combined.isHittable { app.swipeUp() }
            combined.tap()
            let alert = app.alerts["Test camera, lens and audio?"]
            XCTAssertTrue(alert.waitForExistence(timeout: 3))
            alert.buttons["Cancel"].tap()
            XCTAssertFalse(app.buttons["stopTogether"].exists)
            XCTAssertFalse(app.staticTexts["combinedStatus"].exists)
            combined.tap()
            alert.buttons["Start test"].tap()
            let result = app.staticTexts["combinedStatus"]
            XCTAssertTrue(result.waitForExistence(timeout: 4))
            XCTAssertTrue(result.label.contains("physical iPhone"), result.label)
            XCTAssertFalse(app.buttons["stopTogether"].exists)
            XCTAssertFalse(app.buttons["confirmTogether"].exists)
            app.buttons["Done"].tap()
            XCTAssertTrue(app.staticTexts["CAMERA OFF"].waitForExistence(timeout: 6))
        }

        @MainActor
        func testGuidedCheckRequiresUserCameraAction() {
            continueAfterFailure = false
            let app = XCUIApplication()
            app.launchArguments = ["--mock-glasses", "--check-glasses"]
            app.launch()
            XCTAssertTrue(app.navigationBars["Glasses check"].waitForExistence(timeout: 10))
            XCTAssertTrue(app.staticTexts["outputRoute"].waitForExistence(timeout: 5))
            let send = app.buttons["sendLensCard"]
            XCTAssertTrue(send.waitForExistence(timeout: 10))
            XCTAssertFalse(app.buttons["confirmLens"].exists)
            XCTAssertEqual(app.staticTexts["Lens accepted test card"].value as? String, "Pending")
            XCTAssertFalse(app.buttons["Stop camera"].exists)
            send.tap()
            let seen = app.buttons["confirmLens"]
            XCTAssertTrue(seen.waitForExistence(timeout: 20))
            XCTAssertFalse(app.buttons["Stop camera"].exists)
            let frame = app.staticTexts["Camera frame received"]
            XCTAssertEqual(frame.value as? String, "Pending")
            seen.tap()
            app.buttons["testGlassesCamera"].tap()
            let received = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == 'Passed'"), object: frame)
            XCTAssertEqual(XCTWaiter.wait(for: [received], timeout: 15), .completed)
            XCTAssertFalse(app.buttons["Stop camera"].exists)
            app.buttons["Done"].tap()
            XCTAssertTrue(app.staticTexts["CAMERA OFF"].waitForExistence(timeout: 6))
            XCTAssertFalse(app.staticTexts["SELECTED FRAME"].exists)
        }
    #endif

    @MainActor
    func testSetupSwitchAndOfflineCapture() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["--mock-glasses"]
        app.launch()
        XCTAssertTrue(app.buttons["settings"].waitForExistence(timeout: 15))
        record("Home")
        app.buttons["settings"].tap()
        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["glassesState"].waitForExistence(timeout: 5))
        record("Connections")
        app.buttons["Done"].tap()
        app.buttons["source.Glasses"].tap()
        let camera = app.buttons["camera"]
        XCTAssertTrue(camera.waitForExistence(timeout: 5))
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS 'Open camera'"), object: camera)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 12), .completed)
        camera.tap()
        let capture = app.buttons["capture"]
        XCTAssertTrue(capture.waitForExistence(timeout: 10))
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: capture)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 12), .completed)
        record("Glasses preview")
        capture.tap()
        XCTAssertTrue(app.buttons["readOffline"].waitForExistence(timeout: 5))
        record("Selected frame")
        app.buttons["readOffline"].tap()
        XCTAssertTrue(app.navigationBars["On-device text"].waitForExistence(timeout: 12))
        let words = app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] 'Sunday'")).firstMatch
        XCTAssertTrue(words.waitForExistence(timeout: 6))
        record("On-device text")
        app.buttons["Use as question"].tap()
        XCTAssertTrue(app.buttons["source.iPhone"].waitForExistence(timeout: 5))
        app.buttons["source.iPhone"].tap()
        XCTAssertFalse(app.buttons["readOffline"].exists)
        XCTAssertTrue(app.buttons["camera"].exists)
        app.buttons["settings"].tap()
        app.swipeUp()
        let trials = app.buttons["fieldTests"]
        if !trials.isHittable { app.swipeUp() }
        XCTAssertTrue(trials.waitForExistence(timeout: 5))
        trials.tap()
        XCTAssertTrue(app.navigationBars["Field tests"].waitForExistence(timeout: 4))
        record("Field tests")
        app.buttons["Start trial"].tap()
        XCTAssertTrue(app.buttons["Finish trial"].waitForExistence(timeout: 6))
        app.buttons["Finish trial"].tap()
        XCTAssertTrue(app.buttons["Start trial"].waitForExistence(timeout: 6))
        app.swipeUp()
        let empty = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "No camera")).firstMatch
        XCTAssertTrue(empty.waitForExistence(timeout: 5))
        XCTAssertTrue(empty.label.contains("No timed frame"))
        XCTAssertTrue(app.staticTexts["Eligible 0 of 1 · Failed or interrupted 0"].exists)
    }

    @MainActor private func record(_ name: String) {
        let item = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        item.name = name
        item.lifetime = .keepAlways
        add(item)
    }
}
