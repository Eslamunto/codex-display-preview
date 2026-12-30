#if targetEnvironment(simulator)
    import XCTest

    /// Runs only in the opt-in disposable bundle, after testPrepareUI. No camera
    /// content, Codex requests or file approvals on the user's normal installation.
    final class ProjectUITests: XCTestCase {
        // This launches the app with the same address-only URL as the terminal
        // QR. The camera and the system's QR recognition are separate checks.
        @MainActor
        func testPairInvitation() throws {
            guard Bundle(for: Self.self).bundleIdentifier?.hasPrefix("app.codexdisplay.bridge") == true else {
                throw XCTSkip("Use the isolated --tailnet --pair-invite integration in server/.")
            }
            continueAfterFailure = false
            struct Fixture: Decodable {
                let address, invitation, code, expiredCode: String
            }
            let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent(".testPairInvite")
            let data = try Data(contentsOf: file)
            try FileManager.default.removeItem(at: file)
            let fixture = try JSONDecoder().decode(Fixture.self, from: data)
            guard let url = URL(string: fixture.invitation), url.host == "pair" else {
                return XCTFail("Invalid test invitation")
            }
            let app = XCUIApplication()
            app.open(url)
            let address = app.textFields["address"]
            let code = app.secureTextFields["code"]
            let pair = app.buttons["pair"]
            let fingerprint = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Check the fingerprint'")).firstMatch
            XCTAssertTrue(address.waitForExistence(timeout: 12))
            XCTAssertTrue(address.value as? String == fixture.address)
            XCTAssertTrue(fingerprint.label.hasSuffix(String(fixture.address.suffix(10))))
            XCTAssertFalse(pair.isEnabled)
            code.tap()
            code.typeText(fixture.expiredCode)
            waitFor(pair, "enabled == true")
            pair.tap()
            let alert = app.alerts["Connection"]
            XCTAssertTrue(alert.waitForExistence(timeout: 12))
            let expired = alert.staticTexts.matching(NSPredicate(format: "label CONTAINS 'expired'")).firstMatch
            guard expired.waitForExistence(timeout: 3) else {
                // Keep the failure actionable without logging the alert or its values.
                let labels = alert.staticTexts.allElementsBoundByIndex.map(\.label)
                if labels.contains(where: { $0.contains("unconfirmed") }) { return XCTFail("Mac unreachable") }
                if labels.contains(where: { $0.contains("changed") }) { return XCTFail("Form changed") }
                if labels.contains(where: { $0.contains("Unexpected") }) { return XCTFail("Unexpected response") }
                if labels.contains(where: { $0.contains("8 digits") }) { return XCTFail("Code shape") }
                return XCTFail("Missing expiry guidance")
            }
            alert.buttons["OK"].tap()
            waitFor(pair, "enabled == false")
            XCTAssertTrue(address.value as? String == fixture.address)

            // Re-enter the Mac address manually, including its fingerprint.
            address.tap()
            address.typeKey("a", modifierFlags: .command)
            address.typeText(XCUIKeyboardKey.delete.rawValue)
            XCTAssertTrue(fingerprint.waitForNonExistence(timeout: 5))
            address.typeText(fixture.address)
            XCTAssertTrue(address.value as? String == fixture.address)
            XCTAssertTrue(fingerprint.label.hasSuffix(String(fixture.address.suffix(10))))
            XCTAssertFalse(pair.isEnabled)
            code.tap()
            code.typeText(fixture.code)
            waitFor(pair, "enabled == true")
            pair.tap()
            waitFor(app.buttons["pairStatus"], "label == 'Mac'", timeout: 16)

            // A second launch restores the saved Mac even when a new QR
            // references a different fingerprint. It must never send a code.
            app.terminate()
            let alternate = String(fixture.address.dropLast()) + (fixture.address.last == "a" ? "b" : "a")
            let second = URL(string: "codexdisplay://pair?address=" + alternate.addingPercentEncoding(
                withAllowedCharacters: .alphanumerics.union(.init(charactersIn: ".")))!)!
            app.open(second)
            waitFor(app.buttons["pairStatus"], "label == 'Mac'", timeout: 16)
            XCTAssertFalse(address.exists)
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'disconnect your current Mac'")).firstMatch.exists)
            XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Demo'")).firstMatch.exists)
            revokePairing(app)
            XCTAssertFalse(pair.isEnabled)
        }

        @MainActor
        func testMacOfflineDuringTaskRecoversWithoutReplay() throws {
            let app = try submitCardQuestion()
            let status = app.buttons["pairStatus"]
            waitFor(status, "label == 'Offline'", timeout: 18)
            let pending = app.staticTexts["pendingTaskStatus"]
            waitFor(pending, "label == 'Result unknown. The app won’t resend your request.'", timeout: 5)
            let check = app.buttons["Check Mac status"]
            waitFor(check, "enabled == true", timeout: 5)
            waitFor(app.buttons["Cancel"], "enabled == false", timeout: 5)
            waitFor(app.buttons["reviewRequest"], "label CONTAINS 'Connect'", timeout: 5)
            XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "taskProgress").firstMatch.exists)
            XCTAssertFalse(app.buttons["readOffline"].exists)
            XCTAssertFalse(app.buttons["answer"].exists)
            XCTAssertFalse(app.buttons["reviewFile"].exists)
            XCTAssertFalse(app.navigationBars["Review new file"].exists)
            XCTAssertFalse(app.buttons["approve"].exists)
            XCTAssertFalse(app.buttons["send"].exists)
            XCTAssertFalse(app.navigationBars["Review request"].exists)

            // Leave Check Mac status untouched. The foreground watcher must
            // find the original task when the isolated listener comes back.
            waitFor(status, "label == 'Mac'", timeout: 50)
            XCTAssertTrue(check.waitForNonExistence(timeout: 5))
            XCTAssertFalse(pending.exists)
            verifyCardAnswer(app)
            XCTAssertFalse(app.buttons["Cancel"].exists)
            XCTAssertFalse(app.buttons["reviewFile"].exists)
            revokePairing(app)
        }

        @MainActor
        func testMacOfflineDismissesOpenReviewUntilNewTap() throws {
            let app = try submitCardQuestion(draft: true)
            let original = openReview(app)
            XCTAssertTrue(original.text.localizedCaseInsensitiveContains("Aurora 42"))
            XCTAssertTrue(app.buttons["approve"].isEnabled)

            // The second poll of this proposal takes the listener offline.
            // Leave the sheet open and let the normal watcher restore the task.
            let status = app.buttons["pairStatus"]
            waitFor(status, "label == 'Offline'", timeout: 20)
            XCTAssertTrue(app.navigationBars["Review new file"].waitForNonExistence(timeout: 5))
            XCTAssertTrue(app.staticTexts["pendingTaskStatus"].exists)
            XCTAssertFalse(app.buttons["reviewFile"].exists)
            XCTAssertFalse(app.buttons["Cancel"].exists && app.buttons["Cancel"].isEnabled)
            assertReviewHidden(app)

            waitFor(status, "label == 'Mac'", timeout: 50)
            XCTAssertTrue(app.buttons["reviewFile"].waitForExistence(timeout: 6))
            XCTAssertFalse(app.staticTexts["pendingTaskStatus"].exists)
            assertReviewHidden(app)
            let recovered = openReview(app, timeout: 6)
            XCTAssertTrue(recovered == original, "The proposal changed during the outage.")
            let decline = app.buttons["Decline"]
            if !decline.isHittable { app.swipeUp() }
            waitFor(decline, "enabled == true")
            decline.tap()
            XCTAssertTrue(app.staticTexts["Draft declined"].waitForExistence(timeout: 12))
            XCTAssertFalse(app.buttons["reviewFile"].exists)
            assertReviewHidden(app)
            revokePairing(app)
        }

        @MainActor
        private func assertReviewHidden(_ app: XCUIApplication) {
            XCTAssertFalse(app.navigationBars["Review new file"].exists)
            XCTAssertFalse(app.buttons["approve"].exists)
            XCTAssertFalse(app.buttons["Decline"].exists)
            XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Demo/CodexDisplay-'")).firstMatch.exists)
            XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'jacket'")).firstMatch.exists)
        }

        @MainActor
        private func submitCardQuestion(draft: Bool = false) throws -> XCUIApplication {
            guard Bundle(for: Self.self).bundleIdentifier?.hasPrefix("app.codexdisplay.bridge") == true else {
                throw XCTSkip("Use the isolated --ui, --outage or --review-outage integration in server/.")
            }
            continueAfterFailure = false
            let app = XCUIApplication()
            app.launchArguments = ["--mock-glasses"]
            app.launch()
            let connected = app.buttons["pairStatus"]
            waitFor(connected, "label == 'Mac'", timeout: 16)
            XCTAssertTrue(
                app.staticTexts["Demo"].exists || app.buttons["Demo"].exists
                    || app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Demo'")).firstMatch
                        .exists
            )
            app.buttons["source.Glasses"].tap()
            let camera = app.buttons["camera"]
            waitFor(camera, "label CONTAINS 'Open camera'")
            camera.tap()
            let capture = app.buttons["capture"]
            waitFor(capture, "enabled == true")
            capture.tap()
            XCTAssertTrue(app.buttons["readOffline"].waitForExistence(timeout: 6))
            if draft {
                review("Read Welcome.md. Draft a short checklist in English with its exact marker and all three items on the card.", app: app)
                app.buttons["Draft file"].tap()
            } else {
                review("Read Welcome.md. Reply with its marker and all three items on the card in English.", app: app)
            }
            XCTAssertTrue(app.buttons["Remove image"].exists)
            let source = app.descendants(matching: .any).matching(identifier: "imageSource").firstMatch
            XCTAssertTrue(source.waitForExistence(timeout: 5))
            XCTAssertTrue(source.label.contains("Glasses") || (source.value as? String) == "Glasses")
            send(app)
            return app
        }

        @MainActor
        private func verifyCardAnswer(_ app: XCUIApplication) {
            XCTAssertTrue(app.buttons["answer"].waitForExistence(timeout: 125))
            XCTAssertEqual(app.staticTexts["answerSource"].label, "Glasses frame")
            XCTAssertFalse(app.buttons["readOffline"].exists)
            app.buttons["answer"].tap()
            XCTAssertTrue(app.navigationBars["Codex result"].waitForExistence(timeout: 6))
            for term in ["Aurora 42", "water", "map", "jacket"] {
                let answer = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", term)).firstMatch
                XCTAssertTrue(answer.waitForExistence(timeout: 5), "Missing expected synthetic item \(term)")
            }
            app.buttons["Done"].tap()
        }

        @MainActor
        private func openReview(_ app: XCUIApplication, timeout: TimeInterval = 125) -> (file: String, text: String) {
            let reviewFile = app.buttons["reviewFile"]
            XCTAssertTrue(reviewFile.waitForExistence(timeout: timeout))
            reviewFile.tap()
            XCTAssertTrue(app.navigationBars["Review new file"].waitForExistence(timeout: 5))
            let destination = app.staticTexts.matching(
                NSPredicate(format: "label BEGINSWITH 'Demo/CodexDisplay-'")).firstMatch
            let contents = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'jacket'")).firstMatch
            XCTAssertTrue(destination.waitForExistence(timeout: 5))
            XCTAssertTrue(contents.exists)
            return (destination.label, contents.label)
        }

        @MainActor
        func testReviewSelectedFrameThenApproveOneFollowUpDraft() throws {
            let app = try submitCardQuestion()
            verifyCardAnswer(app)
            app.buttons["Clear result"].tap()

            review("Make a short English Markdown checklist of the same three items including the jacket.", app: app)
            app.buttons["Draft file"].tap()
            XCTAssertFalse(app.buttons["Remove image"].exists)
            XCTAssertTrue(app.staticTexts["Text only. No camera feed will be sent."].exists)
            send(app)
            let original = openReview(app)

            // Terminate the actual isolated app at the review boundary. Its Keychain
            // pairing and pending ID must recover the same proposal without saving.
            app.terminate()
            XCTAssertTrue(app.wait(for: .notRunning, timeout: 8))
            app.launch()
            waitFor(app.buttons["pairStatus"], "label == 'Mac'", timeout: 16)
            let reviewFile = app.buttons["reviewFile"]
            XCTAssertTrue(reviewFile.waitForExistence(timeout: 12))
            XCTAssertFalse(app.navigationBars["Review new file"].exists)
            XCTAssertFalse(app.buttons["approve"].exists)
            XCTAssertFalse(app.buttons["readOffline"].exists)
            XCTAssertFalse(app.staticTexts["SHARING LIVE"].exists)
            waitFor(app.buttons["camera"], "label CONTAINS 'Open camera'")
            let recovered = openReview(app, timeout: 6)
            XCTAssertTrue(recovered == original, "The proposal changed after relaunch.")
            let approve = app.buttons["approve"]
            if !approve.isHittable { app.swipeUp() }
            waitFor(approve, "enabled == true")
            approve.tap()
            let verified = app.staticTexts.matching(
                NSPredicate(format: "label BEGINSWITH %@", "Saved and verified " + original.file)
            ).firstMatch
            XCTAssertTrue(verified.waitForExistence(timeout: 12))
            XCTAssertFalse(reviewFile.exists)
            revokePairing(app)
        }

        @MainActor
        private func revokePairing(_ app: XCUIApplication) {
            app.buttons["settings"].tap()
            app.buttons["Revoke pairing"].tap()
            XCTAssertTrue(app.buttons["pair"].waitForExistence(timeout: 10))
        }

        @MainActor
        private func review(_ text: String, app: XCUIApplication) {
            let field = app.descendants(matching: .any).matching(identifier: "prompt").firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 5))
            if !field.isHittable { app.swipeUp() }
            field.tap()
            field.typeText(text)
            app.staticTexts["Codex Display"].tap()
            let review = app.buttons["reviewRequest"]
            if !review.isHittable { app.swipeUp() }
            waitFor(review, "enabled == true")
            review.tap()
            XCTAssertTrue(app.navigationBars["Review request"].waitForExistence(timeout: 6))
        }

        @MainActor
        private func send(_ app: XCUIApplication) {
            let send = app.buttons["send"]
            if !send.isHittable { app.swipeUp() }
            waitFor(send, "enabled == true")
            send.tap()
            XCTAssertTrue(app.navigationBars["Review request"].waitForNonExistence(timeout: 6))
        }

        @MainActor private func waitFor(_ element: XCUIElement, _ predicate: String, timeout: TimeInterval = 12) {
            XCTAssertTrue(element.waitForExistence(timeout: timeout))
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: predicate), object: element)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: timeout), .completed)
        }
    }
#endif
