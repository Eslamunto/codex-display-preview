#if targetEnvironment(simulator)
    import XCTest
    import UIKit
    @testable import CodexDisplay

    /// Opt-in only. server/test-ios.mjs supplies an expiring code in a separate
    /// simulator app container, never via the scheme, launch arguments or logs.
    final class MacIntegrationTests: XCTestCase {
        private struct Fixture: Decodable { let address, code: String }

        /// The opt-in harness creates a new random test bundle and supplies a
        /// single-use credential outside launch arguments and UI screenshots.
        @MainActor
        func testPrepareUI() async throws {
            guard Bundle.main.bundleIdentifier?.hasPrefix("app.codexdisplay.bridge") == true else {
                throw XCTSkip("Use npm run test:ios -- --ui for an isolated UI project.")
            }
            let url = URL.documentsDirectory.appendingPathComponent(".testPair")
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw XCTSkip("UI project was not requested.")
            }
            let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
            try FileManager.default.removeItem(at: url)
            guard Vault.load("mac") == nil, UserDefaults.standard.object(forKey: "pendingTask") == nil else {
                return XCTFail("Expected an isolated app container.")
            }
            let desk = TaskDesk()
            do {
                try await desk.pair(address: fixture.address, code: fixture.code)
            } catch {
                return XCTFail("Could not pair the disposable UI project.")
            }
            XCTAssertTrue(desk.connected)
            XCTAssertEqual(desk.projects.map(\.name), ["Demo"])
            XCTAssertNotNil(Vault.load("mac"))
        }

        @MainActor
        func testPrivateBridge() async throws {
            let path = URL.documentsDirectory.appendingPathComponent(".testPair")
            guard FileManager.default.fileExists(atPath: path.path) else {
                throw XCTSkip("Use npm run test:ios in server/ for a paired bridge.")
            }
            let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: path))
            try FileManager.default.removeItem(at: path)
            guard Vault.load("mac") == nil, UserDefaults.standard.object(forKey: "pendingTask") == nil else {
                return XCTFail("Run the bridge check in a clean integration test container.")
            }

            let details = try PairDetails(fixture.address, code: fixture.code)
            var phase = "connection"
            do {
                if let pin = details.endpoint.pin {
                    phase = "mismatched pin rejection"
                    let mismatch = (pin.first == "0" ? "1" : "0") + String(pin.dropFirst())
                    let invalid = try Endpoint(details.endpoint.origin.absoluteString, pin: mismatch)
                    do {
                        _ = try await MacBridge(invalid).projects()
                        return XCTFail("An untrusted certificate reached the application endpoint.")
                    } catch is URLError {
                        // The correct pin must still complete pairing immediately below.
                    } catch {
                        return XCTFail("Expected a TLS failure before reaching the API.")
                    }
                }
                phase = "pairing and Keychain"
                let original = TaskDesk()
                try await original.pair(address: fixture.address, code: fixture.code)
                guard original.connected, let selected = original.project, selected.name == "Demo",
                    let saved = Vault.load("mac"), !saved.token.isEmpty
                else {
                    return XCTFail("Expected one connected demo project and a stored credential.")
                }
                defer {
                    original.pause()
                    try? Vault.save(nil, as: "mac")
                    UserDefaults.standard.removeObject(forKey: "pendingTask")
                }
                let client = MacBridge(saved.endpoint, token: saved.token)
                let frame = UIGraphicsImageRenderer(size: CGSize(width: 128, height: 128)).jpegData(
                    withCompressionQuality: 0.95
                ) { ctx in
                    UIColor.red.setFill()
                    ctx.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
                }

                phase = "project task and reconnect"
                await original.submit(
                    text:
                        "Read Welcome.md using the project tools. Give the exact project marker and the main color of this image in English.",
                    image: frame, draft: false)
                guard let taskID = original.pendingID else { return XCTFail("No pending request ID saved.") }
                original.pause()
                let studio = Studio()
                let reopened = studio.desk
                let glasses = studio.glasses
                let finder = studio.finder
                addTeardownBlock { await glasses.removeMock() }
                defer {
                    studio.goPrivate()
                    studio.log.stop()
                }
                await studio.boot()
                let answer = try await waitForResult(reopened)
                guard answer.id == taskID, answer.status == .completed,
                    answer.answer?.lowercased().contains("red") == true,
                    answer.answer?.lowercased().contains("aurora 42") == true
                else {
                    return XCTFail("The reconnected answer did not match the local card and camera fixture.")
                }
                XCTAssertNil(reopened.pendingID)

                phase = "DAT simulated camera, selected snapshot and lens response"
                await glasses.enableMock()
                guard glasses.connected, glasses.mockDisplay != nil else {
                    return XCTFail("DAT test glasses did not connect.")
                }
                studio.lensEnabled = true
                studio.spoken = false
                studio.log.start()
                finder.select(.glasses)
                await finder.start()
                for _ in 0..<200 where finder.image == nil {
                    try await Task.sleep(for: .milliseconds(50))
                }
                guard finder.active, !finder.sharing, finder.image != nil else {
                    return XCTFail("No local DAT frame available.")
                }
                await finder.take().value
                XCTAssertNotNil(finder.snapshot)
                XCTAssertEqual(finder.origin, "Glasses")
                XCTAssertFalse(finder.active)
                XCTAssertFalse(glasses.streaming)
                XCTAssertNil(finder.image)
                studio.prompt =
                    "Transcribe the heading and every item on this new board exactly in English. Do not reuse the earlier card."
                guard studio.canAsk else { return XCTFail("Expected the new selected frame to be ready.") }
                await studio.submit(studio.requestReview)
                XCTAssertNil(finder.snapshot)
                XCTAssertNil(finder.origin)
                XCTAssertTrue(studio.prompt.isEmpty)
                XCTAssertFalse(finder.sharing)
                XCTAssertFalse(studio.calling)
                let board = try await waitForResult(reopened)
                guard board.id != taskID, board.status == .completed, let text = board.answer,
                    ["Sunday", "water", "map", "jacket"].allSatisfy({ text.localizedCaseInsensitiveContains($0) })
                else {
                    return XCTFail("The response did not match the synthetic packing board.")
                }
                for _ in 0..<120 where !glasses.displayActive {
                    try await Task.sleep(for: .milliseconds(50))
                }
                XCTAssertTrue(glasses.displayActive)
                XCTAssertFalse(glasses.streaming)
                XCTAssertNil(finder.snapshot)
                XCTAssertNil(reopened.pendingID)
                XCTAssertGreaterThan(studio.log.bytes, 0)

                phase = "review and one-time approval"
                studio.prompt = "Turn the latest board into a short Markdown checklist in English, keeping every item."
                studio.draft = true
                await studio.submit(studio.requestReview)
                XCTAssertFalse(studio.draft)
                let proposed = try await waitForResult(reopened)
                guard proposed.status == .review, let review = proposed.approval,
                    review.content.localizedCaseInsensitiveContains("jacket"),
                    review.destination == "Demo/CodexDisplay-" + proposed.id + ".md",
                    let expiry = review.expiration, expiry > Date()
                else {
                    return XCTFail("Missing draft, destination or review expiry.")
                }
                let presented = try XCTUnwrap(reopened.review)
                guard proposed == presented.job else { return XCTFail("Proposal changed before approval.") }
                await reopened.decide(presented, approve: true)
                guard let result = reopened.current, result.status == .completed,
                    result.answer?.hasSuffix(review.content) == true
                else {
                    return XCTFail("Server did not confirm the reviewed content.")
                }
                do {
                    _ = try await client.review(proposed.id, approval: review.id, approve: true)
                    return XCTFail("A consumed approval was accepted twice.")
                } catch BridgeError.rejected {}

                phase = "cancellation"
                await reopened.submit(text: "Describe the fixture again.", image: nil, draft: false)
                guard let pending = reopened.pendingAction else { return XCTFail("No task to cancel.") }
                await reopened.cancel(pending)
                XCTAssertEqual(reopened.current?.status, .cancelled)

                phase = "privacy after capture"
                studio.goPrivate()
                studio.log.stop()
                XCTAssertFalse(glasses.streaming)
                XCTAssertFalse(glasses.displayActive)
                XCTAssertFalse(finder.active)
                XCTAssertNil(finder.image)
                XCTAssertNil(finder.snapshot)
                XCTAssertNil(finder.origin)
                let report = studio.log.report
                XCTAssertTrue(report.contains("Frame selected · Glasses"))
                XCTAssertTrue(report.contains("Time to task result"))
                XCTAssertTrue(report.contains("App backgrounded"))
                for privateValue in [
                    saved.token, fixture.code, fixture.address, "jacket", "Sunday", "Aurora 42",
                    "Transcribe the heading",
                ] {
                    XCTAssertFalse(report.localizedCaseInsensitiveContains(privateValue))
                }
                studio.log.clear()
                XCTAssertTrue(studio.log.report.isEmpty)

                phase = "revocation"
                try await reopened.forget()
                XCTAssertTrue(Vault.load("mac") == nil)
                do {
                    _ = try await client.projects()
                    return XCTFail("A revoked token was accepted.")
                } catch BridgeError.unauthorized {}
            } catch {
                // URLSession errors can include the private host. Never print the error object.
                XCTFail("Bridge check failed during \(phase), error code \((error as NSError).code).")
            }
        }

        #if DEBUG
            @MainActor
            func testReviewedVoiceReply() async throws {
                struct VoiceFixture: Decodable {
                    let address, code, label: String
                    let thread: UUID
                }
                let url = URL.documentsDirectory.appendingPathComponent(".testVoice")
                guard Bundle.main.bundleIdentifier?.hasPrefix("app.codexdisplay.bridge") == true,
                    FileManager.default.fileExists(atPath: url.path)
                else { throw XCTSkip("Use npm run test:ios -- --tailnet --voice-replies --simulator <UDID>.") }
                let fixture = try JSONDecoder().decode(VoiceFixture.self, from: Data(contentsOf: url))
                try FileManager.default.removeItem(at: url)
                var phase = "pin and pairing"
                do {
                    let details = try PairDetails(fixture.address, code: fixture.code)
                    guard details.endpoint.pin != nil, details.endpoint.origin.port == 18787,
                        Vault.load("replies") == nil else { return XCTFail("Expected a pinned, disposable listener.") }
                    let saved = try await MacBridge(details.endpoint).pairThreads(details.code, replies: true)
                    let client = MacBridge(saved.endpoint, token: saved.token)
                    phase = "synthetic thread selection"
                    let rows = try await client.threads()
                    guard rows.count == 1, rows[0].id == fixture.thread, rows[0].project == "Demo"
                    else { return XCTFail("Refusing to send outside the synthetic thread.") }
                    let io = SilentSpeechIO()
                    io.privateOutputs = nil
                    io.otherOutputs = [(.bluetoothHFP, "mock")]
                    io.handsFreeInput = true
                    let voice = ThreadVoice(speech: Speech(io: io), open: client.threadDetail, send: client.sendReply)
                    let browser = ThreadBrowser()
                    defer { browser.stop() }
                    browser.start(rows, check: client.checkThreads, voice: voice, read: client.threadAnswer)
                    func select(_ action: ThreadAction) throws {
                        let screen = try XCTUnwrap(browser.screen)
                        guard screen.actions.contains(action) else { throw BridgeError.invalid }
                        browser.tap(action, on: screen.id)
                    }
                    try select(.open)
                    try select(.open)
                    try await waitUntil { browser.screen?.actions.contains(.reply) == true }
                    guard browser.screen?.body.contains("READY") == true else { return XCTFail("Missing seed answer.") }
                    phase = "mock dictation and transcript review"
                    try select(.reply)
                    try await waitUntil { voice.speech.listening }
                    let question = "Repeat the label only."
                    io.receive?(question, true, false)
                    guard let review = browser.screen, review.body == question, review.actions.contains(.send)
                    else { return XCTFail("Review must show the exact synthetic question.") }
                    phase = "confirmed delivery"
                    try select(.send)
                    let pending = try XCTUnwrap(browser.screen?.id)
                    browser.tap(.send, on: review.id) // Stale callbacks must never start another turn.
                    for _ in 0..<1500 {
                        guard browser.screen?.id == pending else { break }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    guard browser.screen?.body.contains(fixture.label) == true
                    else { return XCTFail("The reviewed reply did not return the generated label.") }
                    browser.stop()
                    phase = "revocation"
                    try await client.revokeThreads(replies: true)
                    do {
                        try await client.checkThreads()
                        XCTFail("Voice pairing still active after revocation.")
                    } catch BridgeError.unauthorized {}
                } catch {
                    XCTFail("Voice reply check failed during \(phase).")
                }
            }

            @MainActor
            func testReviewedCameraSwitch() async throws {
                let url = URL.documentsDirectory.appendingPathComponent(".testSwitch")
                guard Bundle.main.bundleIdentifier?.hasPrefix("app.codexdisplay.bridge") == true,
                    FileManager.default.fileExists(atPath: url.path)
                else { throw XCTSkip("Use npm run test:ios -- --tailnet --camera-switch.") }
                let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
                try FileManager.default.removeItem(at: url)
                guard Vault.load("mac") == nil, UserDefaults.standard.object(forKey: "pendingTask") == nil else {
                    return XCTFail("Expected an isolated app container.")
                }
                let journey = CameraSwitchJourney()
                let studio = journey.studio
                let glasses = studio.glasses
                let desk = studio.desk
                addTeardownBlock { await glasses.removeMock() }
                defer {
                    studio.goPrivate()
                    try? Vault.save(nil, as: "mac")
                }
                var phase = "pair"
                do {
                    try await desk.pair(address: fixture.address, code: fixture.code)
                    guard desk.projects.map(\.name) == ["Demo"], let saved = desk.credential, saved.endpoint.pin != nil
                    else { return XCTFail("A single pinned Demo is required.") }
                    let client = MacBridge(saved.endpoint, token: saved.token)
                    studio.lensEnabled = false
                    studio.spoken = false
                    await glasses.enableMock()
                    guard glasses.connected else { return XCTFail("Mock glasses did not connect.") }
                    var tasks = Set<String>()
                    for source in [LensSource.phone, .glasses, .phone] {
                        phase = "capture \(tasks.count + 1)"
                        try await journey.capture(source)
                        studio.onDeviceText = nil
                        studio.prompt = "Transcribe only the attached image in English. Include all visible text, the heading, every list item and any footer. Ignore previous images."
                        let reviewed = studio.requestReview
                        XCTAssertEqual(studio.finder.origin, source.rawValue)
                        XCTAssertTrue(studio.canAsk && !studio.draft && !studio.calling)
                        XCTAssertNil(desk.pendingID)
                        phase = "answer \(tasks.count + 1)"
                        await studio.submit(reviewed)
                        XCTAssertNil(studio.finder.snapshot)
                        XCTAssertNil(studio.finder.origin)
                        XCTAssertFalse(studio.finder.sharing || studio.finder.active || studio.live.videoEnabled)
                        let result = try await waitForResult(desk)
                        guard result.status == .completed, let text = result.answer, tasks.insert(result.id).inserted
                        else { return XCTFail("Expected one fresh answer per reviewed frame.") }
                        XCTAssertEqual(desk.currentOrigin, source.rawValue)
                        journey.checkCard(text, from: source)
                        XCTAssertNil(desk.pendingID)
                    }
                    phase = "revocation"
                    try await desk.forget()
                    XCTAssertNil(Vault.load("mac"))
                    do {
                        _ = try await client.projects()
                        XCTFail("A revoked test credential was accepted.")
                    } catch BridgeError.unauthorized {}
                } catch {
                    XCTFail("Camera switching failed during \(phase), error code \((error as NSError).code).")
                }
            }
        #endif

        @MainActor
        private func waitForResult(_ desk: TaskDesk) async throws -> Job {
            for _ in 0..<250 {
                if let result = desk.current, result.status != .running && result.status != .queued {
                    return result
                }
                if desk.problem != nil { throw ServiceError("Bridge request failed.") }
                try await Task.sleep(for: .milliseconds(500))
            }
            throw ServiceError("Bridge test timed out.")
        }
    }
#endif
