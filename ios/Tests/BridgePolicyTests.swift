import XCTest

@testable import CodexDisplay

final class BridgePolicyTests: XCTestCase {
    func testPinnedLiveRestoresAsMacEvenWithoutPreferences() throws {
        let origin = "https://paired.invalid"
        let pin = String(repeating: "a", count: 64)
        // This is the pre-route Keychain shape. It has neither a scope nor a route flag.
        let json = #"{"endpoint":{"origin":"\#(origin)","pin":"\#(pin)"},"token":"device"}"#
        let old = try JSONDecoder().decode(Credential.self, from: Data(json.utf8))
        let mac = Credential(endpoint: try Endpoint(origin, pin: pin), token: "project")
        let changed = Credential(endpoint: try Endpoint(origin, pin: String(repeating: "b", count: 64)), token: "other")
        XCTAssertThrowsError(try old.liveBroker(pairedWith: nil, legacyProxy: false))
        XCTAssertThrowsError(try old.liveBroker(pairedWith: changed, legacyProxy: false))
        XCTAssertEqual(try old.liveBroker(pairedWith: mac, legacyProxy: false).path, "/live")
    }

    func testUnpinnedLivePreservesStoredRouteAndLegacyChoice() throws {
        let endpoint = try Endpoint("https://broker.invalid")
        let mac = Credential(endpoint: endpoint, token: "project")
        let old = Credential(endpoint: endpoint, token: "device")
        XCTAssertEqual(try old.liveBroker(pairedWith: nil, legacyProxy: false), endpoint.origin)
        XCTAssertEqual(try old.liveBroker(pairedWith: mac, legacyProxy: true).path, "/live")
        for proxy in [true, false] {
            let saved = Credential(endpoint: endpoint, token: "device", liveViaMac: proxy)
            let encoded = try JSONEncoder().encode(saved)
            let restored = try JSONDecoder().decode(Credential.self, from: encoded)
            let expected = proxy ? endpoint.origin.appendingPathComponent("live") : endpoint.origin
            XCTAssertEqual(try restored.liveBroker(pairedWith: mac, legacyProxy: !proxy), expected)
            if proxy {
                XCTAssertThrowsError(try restored.liveBroker(pairedWith: nil, legacyProxy: false))
            } else {
                XCTAssertEqual(try restored.liveBroker(pairedWith: nil, legacyProxy: true), endpoint.origin)
            }
        }
    }

    func testMacAuthorizationCannotBeReusedForLive() throws {
        let endpoint = try Endpoint("https://mac.invalid")
        let mac = Credential(endpoint: endpoint, token: String(repeating: "T", count: 43), taskScope: UUID())
        XCTAssertThrowsError(try mac.liveBroker(pairedWith: nil, legacyProxy: false))
        let viaMac = Credential(endpoint: endpoint, token: mac.token, liveViaMac: true)
        let direct = Credential(endpoint: try Endpoint("https://other.invalid"), token: mac.token, liveViaMac: false)
        for item in [viaMac, direct] {
            XCTAssertThrowsError(try item.liveBroker(pairedWith: mac, legacyProxy: false))
        }
    }

    #if DEBUG && targetEnvironment(simulator)
        @MainActor
        func testPermissionChecksDoNotRequestCaptureOrLensOutput() async throws {
            let glasses = GlassesController()
            let before = await glasses.cameraPermissionGranted()
            XCTAssertNil(before)
            addTeardownBlock { await glasses.removeMock() }
            await glasses.enableMock()
            XCTAssertTrue(glasses.connected)
            for granted in [false, true] {
                glasses.mockPermission(granted: granted)
                let available = await glasses.cameraPermissionGranted()
                XCTAssertEqual(available, granted)
                XCTAssertFalse(glasses.cameraInUse || glasses.streaming || glasses.displayActive)
                XCTAssertEqual(glasses.cardsDelivered, 0)
            }
        }
    #endif

    @MainActor
    func testMixedTrialOnlyEstimatesCostOnceEveryCallIsConfirmed() throws {
        let log = FieldLog()
        log.start()
        let first = try XCTUnwrap(log.beginLiveMeasurements())
        first.mediaStopped()
        first.finish(60)
        let next = try XCTUnwrap(log.beginLiveMeasurements())
        log.record("Live video started")
        log.record("Live video stopped")
        next.mediaStopped()
        log.stop()
        XCTAssertTrue(log.report.contains("Live usage 60.00 s"))
        XCTAssertTrue(log.report.contains("final usage pending"))
        XCTAssertFalse(log.report.contains("$"))
        next.finish(nil)
        XCTAssertTrue(log.report.contains("final usage unavailable"))
        XCTAssertFalse(log.report.contains("$"))

        log.start()
        let final = try XCTUnwrap(log.beginLiveMeasurements())
        final.mediaStopped()
        log.stop()
        final.finish(60)
        XCTAssertTrue(log.history[0].contains("est. $"))
        XCTAssertFalse(log.history[1].contains("$"))
    }

    func testAnswersUseEmphasisWithoutLinksOrChangesToTheReviewText() {
        let original = "The marker is **Aurora 42**.\n\n1. Pack a jacket."
        let answer = ReplyText(original)
        XCTAssertEqual(answer.spoken, "The marker is Aurora 42.\n\n1. Pack a jacket.")
        XCTAssertTrue(
            answer.formatted.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        for string in ["**Open** [file](https://example.org)", "<b>**test**</b>", "```swift\nlet a = 1\n```"] {
            XCTAssertEqual(ReplyText(string).spoken, string)
            XCTAssertTrue(ReplyText(string).formatted.runs.allSatisfy { $0.link == nil })
        }
        let approval = Job.Approval(id: "one", destination: "Demo/test.md", content: original, expiresAt: "")
        XCTAssertEqual(approval.content, original)
    }

    func testPairingCannotCarryURLsWithCredentialsOrParameters() throws {
        let key = String(repeating: "5", count: 64)
        let address = "https://192.168.1.4:8787#" + key
        let details = try PairDetails(address, code: "00001234")
        XCTAssertEqual(details.endpoint.origin.absoluteString, "https://192.168.1.4:8787")
        XCTAssertEqual(details.endpoint.pin, key)
        for value in [
            "http://192.168.0.2", "https://user@server", "file:///tmp/a", "https://host/other", "https://host?token=x",
            "https://host#dead", "https://host##",
        ] {
            XCTAssertThrowsError(try PairDetails(value, code: "12345678"))
        }
        for value in ["123", "123456789", "1234567x", "abcdefgh"] {
            XCTAssertThrowsError(try PairDetails(address, code: value))
        }
    }

    func testTaskApprovalExpiry() throws {
        for suffix in ["Z", ".477Z"] {
            let approval = Job.Approval(
                id: "one", destination: "Demo/test.md", content: "A", expiresAt: "2023-02-01T12:00:00" + suffix)
            XCTAssertNotNil(approval.expiration)
        }
        XCTAssertTrue(Job.Status.review.pending)
        XCTAssertFalse(Job.Status.cancelled.pending)
        XCTAssertFalse(Job.Status.failed.pending)
    }

    @MainActor
    func testNeverPersistOpenAISecretAsLiveDeviceToken() {
        let studio = Studio()
        XCTAssertThrowsError(
            try studio.connectLive(
                address: "https://example.com", token: "sk-" + String(repeating: "x", count: 42), throughMac: false))
        XCTAssertThrowsError(try studio.connectLive(address: "https://example.com", token: "short", throughMac: false))
    }

    @MainActor
    func testResetClearsVisibleDataAndReleaseOnSwitch() {
        let model = Studio()
        model.prompt = "synthetic prompt"
        model.onDeviceText = "test fixture"
        model.reply = "answer"
        let surface = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 60)).image { _ in
            UIColor.blue.setFill()
            UIRectFill(.init(x: 0, y: 0, width: 20, height: 60))
        }
        model.finder.attach(surface)
        model.finder.select(.glasses)
        XCTAssertNil(model.finder.snapshot)
        model.finder.attach(surface)
        model.goPrivate()
        XCTAssertNil(model.finder.snapshot)
        XCTAssertNil(model.onDeviceText)
        XCTAssertTrue(model.reply.isEmpty && model.prompt.isEmpty)
        XCTAssertFalse(model.finder.sharing || model.finder.active || model.calling)
    }
}
