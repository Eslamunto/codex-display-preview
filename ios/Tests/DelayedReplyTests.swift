#if DEBUG
    import AVFoundation
    import Combine
    import UIKit
    import XCTest
    @testable import CodexDisplay

    /// Hold a POST until the test has completed the relevant lifecycle transition.
    /// Each test owns a separate in-process endpoint, including across a simulated relaunch.
    private final class DelayedTransport: URLProtocol {
        @MainActor static var handlers: [String: (DelayedTransport) -> Void] = [:]

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            Task { @MainActor in
                guard let host = request.url?.host, let handle = Self.handlers[host] else {
                    client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
                    return
                }
                handle(self)
            }
        }

        func reply(_ status: Int, _ json: String) {
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(json.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    @MainActor
    private final class DelayedMac {
        private let host = UUID().uuidString.lowercased() + ".invalid"
        private let storage: FixturePreferences
        let id = UUID().uuidString.lowercased()
        let received = XCTestExpectation(description: "Mac received the POST")
        let reading = XCTestExpectation(description: "Mac received the pending lookup")
        let listingRequested = XCTestExpectation(description: "Mac received the project lookup")
        var delayListing = false
        private(set) var heldListing: DelayedTransport?
        var listingStatus = 200
        var listing = #"{"projects":[{"id":"demo","name":"Demo"},{"id":"other","name":"Other"}]}"#
        var delayNextRead = false
        var rejectWrites = false
        private(set) var heldRead: DelayedTransport?
        private let challenge = UUID().uuidString.lowercased()
        var savedAnswer: String { "Saved and verified Demo/CodexDisplay-" + id + ".md\n\nDraft" }
        var savedReceipt: String {
            #"{"id":"\#(id)","projectId":"demo","status":"completed","progress":"Saved and verified Demo/CodexDisplay-\#(id).md","answer":"Saved and verified Demo/CodexDisplay-\#(id).md\n\nDraft"}"#
        }
        var review: String {
            #"{"id":"\#(id)","projectId":"demo","status":"review","progress":"Review","approval":{"id":"\#(challenge)","content":"Draft","destination":"Demo/CodexDisplay-\#(id).md","expiresAt":"2090-01-01T00:00:00Z"}}"#
        }
        private(set) var held: DelayedTransport?
        private(set) var posts = [String]()
        private(set) var receiptReads = 0
        var saved = false
        var offline = false
        var receipt: String { receipt(for: id) }

        func receipt(for id: String) -> String {
            #"{"id":"\#(id)","projectId":"demo","status":"completed","progress":"Saved and verified","answer":"Saved once"}"#
        }

        init() throws {
            storage = try FixturePreferences()
            DelayedTransport.handlers[host] = { [weak self] in self?.handle($0) }
        }

        func desk(recoverReview: Bool = false) throws -> TaskDesk {
            if recoverReview { storage.defaults.set(id, forKey: "pendingTask") }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [DelayedTransport.self]
            let credential = Credential(endpoint: try Endpoint("https://" + host), token: "fixture")
            return TaskDesk(testCredential: credential, session: URLSession(configuration: config), preferences: storage.defaults)
        }

        func close() {
            DelayedTransport.handlers.removeValue(forKey: host)
            storage.close()
        }

        private func handle(_ transport: DelayedTransport) {
            let path = transport.request.url!.path
            switch (transport.request.httpMethod, path) {
            case ("GET", "/v1/projects"):
                if offline {
                    transport.reply(503, "{}")
                    return
                }
                if delayListing {
                    delayListing = false
                    heldListing = transport
                    listingRequested.fulfill()
                    return
                }
                transport.reply(listingStatus, listing)
            case ("GET", "/v1/tasks/" + id):
                if delayNextRead {
                    delayNextRead = false
                    heldRead = transport
                    reading.fulfill()
                } else if saved {
                    receiptReads += 1
                    transport.reply(200, posts.contains("/v1/tasks/" + id + "/review") ? savedReceipt : receipt)
                } else {
                    transport.reply(200, review)
                }
            case ("POST", _):
                posts.append(path)
                if rejectWrites {
                    transport.reply(409, #"{"error":"Invalid decision."}"#)
                    return
                }
                guard held == nil else {
                    XCTFail("Unexpected POST replay")
                    transport.reply(409, #"{"error":"Replay"}"#)
                    return
                }
                held = transport
                received.fulfill()
            default:
                XCTFail("Unexpected bridge request")
                transport.reply(404, #"{"error":"Missing"}"#)
            }
        }
    }

    final class DelayedReplyTests: XCTestCase {
        @MainActor
        private func reviewedSend(_ studio: Studio) -> () async -> Void {
            let review = studio.requestReview
            return { await studio.submit(review) }
        }

        @MainActor
        private func checkStaleSend(
            startWithImage: Bool, mutate: (Studio, UIImage) throws -> Void
        ) async throws {
            let mac = try DelayedMac()
            defer { mac.close() }
            mac.rejectWrites = true
            let studio = Studio(desk: try mac.desk(), speech: Speech(io: SilentSpeechIO()))
            defer { studio.goPrivate() }
            await studio.desk.refresh()
            studio.prompt = "Describe this card"
            let image = UIGraphicsImageRenderer(size: CGSize(width: 80, height: 60)).image { context in
                UIColor.blue.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 80, height: 60))
            }
            if startWithImage { studio.finder.attach(image, name: "iPhone") }
            let send = reviewedSend(studio)
            try mutate(studio, image)
            let latest = studio.finder.snapshot
            await send()
            XCTAssertEqual(mac.posts, [], "A stale review reached the bridge.")
            XCTAssertNil(studio.desk.pendingID)
            XCTAssertTrue(studio.finder.snapshot === latest)
            XCTAssertEqual(studio.prompt, "Describe this card")

            // A new explicit review of the current state can still send once.
            await reviewedSend(studio)()
            XCTAssertEqual(mac.posts, ["/v1/tasks"])
        }

        @MainActor
        func testTextOnlyReviewRejectsALatePhoto() async throws {
            try await checkStaleSend(startWithImage: false) { studio, image in
                studio.finder.attach(image)
            }
        }

        @MainActor
        func testReviewedFrameCannotBeReplacedBeforeSubmission() async throws {
            try await checkStaleSend(startWithImage: true) { studio, image in
                studio.finder.attach(UIImage(cgImage: try XCTUnwrap(image.cgImage)), name: "Glasses")
            }
        }

        @MainActor
        func testRemovingReviewedFrameDoesNotAuthorizeTextOnlySend() async throws {
            try await checkStaleSend(startWithImage: true) { studio, _ in
                studio.finder.remove()
            }
        }

        @MainActor
        func testReattachingSameImageRequiresNewReview() async throws {
            try await checkStaleSend(startWithImage: true) { studio, image in
                studio.finder.remove()
                studio.finder.attach(image, name: "iPhone")
            }
        }

        @MainActor
        func testProjectSwitchDuringOfflineReadingKeepsTheSelectedCard() async throws {
            let mac = try DelayedMac()
            defer { mac.close() }
            let studio = Studio(desk: try mac.desk(), speech: Speech(io: SilentSpeechIO()))
            defer { studio.goPrivate() }
            await studio.desk.refresh()
            let image = UIGraphicsImageRenderer(size: CGSize(width: 510, height: 160)).image { context in
                UIColor.white.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 510, height: 160))
                ("PINE 27" as NSString).draw(at: CGPoint(x: 45, y: 32), withAttributes: [
                    .font: UIFont.boldSystemFont(ofSize: 78), .foregroundColor: UIColor.black,
                ])
            }
            studio.finder.attach(image, name: "iPhone")
            let old = studio.requestReview
            let switchProject = studio.$reading.sink { reading in
                if reading { studio.selectProject("other") }
            }
            defer { switchProject.cancel() }
            await studio.readText()
            XCTAssertFalse(studio.reading)
            XCTAssertTrue(studio.onDeviceText?.contains("PINE 27") == true)
            XCTAssertNotEqual(old, studio.requestReview)
            XCTAssertTrue(studio.finder.snapshot === image)
            XCTAssertTrue(mac.posts.isEmpty)
        }

        @MainActor
        func testReturningToPreviousProjectRequiresNewFrameReview() async throws {
            try await checkStaleSend(startWithImage: true) { studio, _ in
                studio.selectProject("other")
                studio.selectProject("demo")
            }
        }

        @MainActor
        func testIdleChangeRemovesOldAnswerAndInvalidatesReviewEvenAfterRestoration() async throws {
            let mac = try DelayedMac()
            defer { mac.close() }
            let desk = try mac.desk(recoverReview: true)
            let studio = Studio(desk: desk, speech: Speech(io: SilentSpeechIO()))
            defer { studio.goPrivate() }
            mac.saved = true
            await desk.refresh()
            XCTAssertEqual(desk.current?.answer, "Saved once")
            studio.result = true
            studio.prompt = "Next question"
            let previous = studio.requestReview
            let original = mac.listing
            mac.listing = #"{"projects":[{"id":"other","name":"Other"}]}"#
            await desk.checkConnection()
            XCTAssertEqual(desk.project?.id, "other")
            XCTAssertNil(desk.current)
            XCTAssertFalse(studio.result)
            mac.listing = original
            await desk.checkConnection()
            studio.selectProject("demo")
            mac.rejectWrites = true
            await studio.submit(previous)
            XCTAssertTrue(mac.posts.isEmpty)
            XCTAssertEqual(studio.prompt, "Next question")
            await studio.submit(studio.requestReview)
            XCTAssertEqual(mac.posts, ["/v1/tasks"])
        }

        @MainActor
        func testSameProjectIDRenamedAndRestoredNeedsFreshReview() async throws {
            let mac = try DelayedMac()
            defer { mac.close() }
            let studio = Studio(desk: try mac.desk(), speech: Speech(io: SilentSpeechIO()))
            defer { studio.goPrivate() }
            await studio.desk.refresh()
            studio.prompt = "Private question"
            let previous = studio.requestReview
            let original = mac.listing
            mac.listing = #"{"projects":[{"id":"demo","name":"Different"}]}"#
            await studio.desk.refresh()
            XCTAssertEqual(studio.desk.project?.name, "Different")
            mac.listing = original
            await studio.desk.refresh()
            mac.rejectWrites = true
            await studio.submit(previous)
            XCTAssertTrue(mac.posts.isEmpty)
        }

        @MainActor
        func testReorderingProjectsKeepsSelectionAndReview() async throws {
            let mac = try DelayedMac()
            defer { mac.close() }
            let studio = Studio(desk: try mac.desk(), speech: Speech(io: SilentSpeechIO()))
            defer { studio.goPrivate() }
            await studio.desk.refresh()
            let previous = studio.requestReview
            mac.listing = #"{"projects":[{"id":"other","name":"Other"},{"id":"demo","name":"Demo"}]}"#
            await studio.desk.checkConnection()
            XCTAssertEqual(studio.desk.projects.first?.id, "other")
            XCTAssertEqual(studio.requestReview, previous)
            XCTAssertEqual(studio.desk.selected, "demo")
        }

        @MainActor
        func testRestoredConnectionRequiresNewRequestReview() async throws {
            let mac = try DelayedMac()
            defer { mac.close() }
            let studio = Studio(desk: try mac.desk(), speech: Speech(io: SilentSpeechIO()))
            defer { studio.goPrivate() }
            await studio.desk.refresh()
            studio.prompt = "Question"
            let old = studio.requestReview
            mac.offline = true
            await studio.desk.checkConnection()
            XCTAssertFalse(studio.desk.connected)
            mac.offline = false
            await studio.desk.checkConnection()
            XCTAssertTrue(studio.desk.connected)
            mac.rejectWrites = true
            await studio.submit(old)
            XCTAssertTrue(mac.posts.isEmpty)
            await studio.submit(studio.requestReview)
            XCTAssertEqual(mac.posts, ["/v1/tasks"])
        }

        @MainActor
        func testLateIdleFailureCannotDisconnectNewerSuccessfulCheck() async throws {
            let mac = try DelayedMac()
            defer { mac.close() }
            let desk = try mac.desk()
            await desk.refresh()
            mac.delayListing = true
            let first = Task { await desk.checkConnection() }
            await fulfillment(of: [mac.listingRequested], timeout: 5)
            XCTAssertFalse(desk.checking)
            await desk.checkConnection()
            try XCTUnwrap(mac.heldListing).reply(401, "{}")
            await first.value
            XCTAssertTrue(desk.connected)
            XCTAssertNil(desk.problem)
        }

        @MainActor
        func testLateListingCannotRestoreRevokedAccess() async throws {
            let mac = try DelayedMac()
            defer { mac.close() }
            let desk = try mac.desk()
            await desk.refresh()
            mac.delayListing = true
            let first = Task { await desk.checkConnection() }
            await fulfillment(of: [mac.listingRequested], timeout: 5)
            mac.listingStatus = 401
            await desk.checkConnection()
            try XCTUnwrap(mac.heldListing).reply(200, #"{"projects":[{"id":"old","name":"Old"}]}"#)
            await first.value
            XCTAssertFalse(desk.connected)
            XCTAssertNotEqual(desk.selected, "old")
            await desk.submit(text: "Offline", image: nil, draft: false)
            XCTAssertTrue(mac.posts.isEmpty)
        }

        @MainActor
        func testResumeWaitsForCurrentMacStatusBeforeShowingConnected() async throws {
            let mac = try DelayedMac()
            defer { mac.close() }
            let desk = try mac.desk()
            await desk.refresh()
            desk.pause()
            mac.delayListing = true
            let check = Task { await desk.resume() }
            await fulfillment(of: [mac.listingRequested], timeout: 5)
            XCTAssertTrue(desk.checking)
            XCTAssertTrue(desk.waitingForMac)
            XCTAssertFalse(desk.connected)
            try XCTUnwrap(mac.heldListing).reply(200, mac.listing)
            await check.value
            XCTAssertFalse(desk.waitingForMac)
            XCTAssertTrue(desk.connected)
        }

        @MainActor
        func testPendingDecisionRemainsVisibleAsUnknownOnResumeUntilReceipt() async throws {
            let mac = try DelayedMac()
            defer { mac.close() }
            let desk = try mac.desk(recoverReview: true)
            await desk.refresh()
            let action = try XCTUnwrap(desk.review)
            let post = Task { await desk.decide(action, approve: true) }
            await fulfillment(of: [mac.received], timeout: 5)
            desk.pause()
            await desk.resume()
            XCTAssertTrue(desk.pending)
            XCTAssertTrue(desk.waitingForMac)
            XCTAssertFalse(desk.hasCurrentTaskStatus)
            XCTAssertNil(desk.current)
            XCTAssertNil(desk.pendingAction)
            await desk.checkConnection()
            try XCTUnwrap(mac.held).reply(200, mac.savedReceipt)
            await post.value
            XCTAssertFalse(desk.waitingForMac)
            XCTAssertTrue(desk.connected)
            XCTAssertEqual(desk.current?.answer, mac.savedAnswer)
            XCTAssertFalse(desk.pending)
            XCTAssertEqual(mac.posts, ["/v1/tasks/" + mac.id + "/review"])
        }

        @MainActor
        func testUntrustedListingsDisableSendAndKeepFaultTextPrivate() async throws {
            let mac = try DelayedMac()
            defer { mac.close() }
            let desk = try mac.desk()
            mac.rejectWrites = true
            let valid = mac.listing
            for (status, body) in [
                (429, #"{"error":"Private upstream detail"}"#),
                (202, valid), (206, valid),
                (200, #"{"projects":[]}"#),
                (200, #"{"projects":[{"id":"demo","name":"A"},{"id":"demo","name":"B"}]}"#),
                (200, #"{"projects":[{"id":" ","name":"Demo"}]}"#),
                (200, #"{"projects":[{"id":"demo","name":" "}]}"#),
            ] {
                mac.listingStatus = 200
                mac.listing = valid
                await desk.refresh()
                XCTAssertTrue(desk.connected)
                mac.listingStatus = status
                mac.listing = body
                await desk.checkConnection()
                XCTAssertFalse(desk.connected, "Accepted listing with status \(status)")
                XCTAssertNotNil(desk.problem)
                XCTAssertFalse(desk.problem?.contains("Private upstream detail") == true)
                await desk.submit(text: "Can't send", image: nil, draft: false)
                XCTAssertNil(desk.pendingID)
            }
            XCTAssertTrue(mac.posts.isEmpty)
        }

        @MainActor
        func testAmbiguousProjectListPreservesPendingIDUntilVerifiedLookup() async throws {
            let mac = try DelayedMac()
            defer { mac.close() }
            let desk = try mac.desk(recoverReview: true)
            mac.saved = true
            let valid = mac.listing
            mac.listing = #"{"projects":[{"id":"demo","name":"A"},{"id":"demo","name":"B"}]}"#
            await desk.resume()
            XCTAssertFalse(desk.connected)
            XCTAssertEqual(desk.pendingID, mac.id)
            XCTAssertEqual(mac.receiptReads, 0)
            mac.listing = valid
            await desk.checkConnection()
            XCTAssertEqual(desk.current?.answer, "Saved once")
            XCTAssertEqual(mac.receiptReads, 1)
            XCTAssertTrue(mac.posts.isEmpty)
        }

        @MainActor
        func testChangingProjectInvalidatesCameraReview() async throws {
            try await checkStaleSend(startWithImage: true) { studio, _ in
                studio.selectProject("other")
            }
        }

        @MainActor
        func testDelayedAnswerKeepsSubmittedSourceAndNewSelection() async throws {
            let mac = try DelayedMac()
            defer { mac.close() }
            let studio = Studio(desk: try mac.desk(), speech: Speech(io: SilentSpeechIO()))
            defer { studio.goPrivate() }
            await studio.desk.refresh()
            let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40)).image { _ in }
            studio.finder.select(.glasses)
            studio.finder.attach(image, name: "Glasses")
            studio.prompt = "Describe this card"
            let send = reviewedSend(studio)
            let submission = Task { await send() }
            await fulfillment(of: [mac.received], timeout: 5)
            let held = try XCTUnwrap(mac.held)
            let id = try XCTUnwrap(studio.desk.pendingID)
            studio.selectCamera(.phone)
            studio.finder.attach(image, name: "iPhone")
            held.reply(200, mac.receipt(for: id))
            await submission.value
            XCTAssertEqual(studio.desk.current?.answer, "Saved once")
            XCTAssertEqual(studio.desk.currentOrigin, "Glasses")
            XCTAssertEqual(studio.finder.origin, "iPhone")
            XCTAssertTrue(studio.finder.snapshot === image)
            studio.clearResult()
            XCTAssertNil(studio.desk.currentOrigin)
            XCTAssertTrue(studio.finder.snapshot === image)
        }

        #if targetEnvironment(simulator)
            @MainActor
            private func prepareLens(_ studio: Studio) async throws {
                let glasses = studio.glasses
                let original = (studio.lensEnabled, studio.spoken)
                addTeardownBlock { @MainActor in
                    studio.goPrivate()
                    (studio.lensEnabled, studio.spoken) = original
                    await glasses.removeMock()
                }
                await glasses.enableMock()
                XCTAssertTrue(glasses.connected, glasses.status)
                _ = try XCTUnwrap(glasses.mockDisplay)
                studio.spoken = false
                studio.lensEnabled = true
            }

            @MainActor
            func testDisablingSpeechWithdrawsConsentForPendingAnswer() async throws {
                let mac = try DelayedMac()
                defer { mac.close() }
                let studio = Studio(desk: try mac.desk(), speech: Speech(io: SilentSpeechIO()))
                let previous = studio.spoken
                defer { studio.spoken = previous }
                await studio.desk.refresh()
                studio.spoken = true
                studio.prompt = "Private fixture question"
                let submission = Task { await studio.submit(studio.requestReview) }
                await fulfillment(of: [mac.received], timeout: 5)
                let held = try XCTUnwrap(mac.held)
                XCTAssertTrue(studio.canReadReplyAutomatically)
                studio.spoken = false
                studio.spoken = true
                XCTAssertFalse(studio.canReadReplyAutomatically)
                // Never drive the system synthesizer, even on a regression.
                held.reply(409, #"{"error":"This project is busy."}"#)
                await submission.value
            }

            @MainActor
            func testReenablingLensCannotReplayQueuedCard() async throws {
                let mac = try DelayedMac()
                defer { mac.close() }
                let studio = Studio(desk: try mac.desk())
                try await prepareLens(studio)
                let glasses = studio.glasses
                studio.showCard("Display", "Old caption", delay: 150)
                studio.lensEnabled = false
                studio.lensEnabled = true
                try await Task.sleep(for: .milliseconds(750))
                XCTAssertEqual(glasses.cardsDelivered, 0)
                XCTAssertFalse(glasses.displayActive)
                studio.showCard("Display", "New caption")
                try await waitUntil { glasses.cardsDelivered == 1 && glasses.displayActive }
            }

            @MainActor
            func testProjectSwitchClearsTaskOutput() async throws {
                try await checkTaskOutputRemoval(unpair: false)
            }

            @MainActor
            func testPairingRemovalClearsTaskOutput() async throws {
                try await checkTaskOutputRemoval(unpair: true)
            }

            @MainActor
            private func checkTaskOutputRemoval(unpair: Bool) async throws {
                let mac = try DelayedMac()
                defer { mac.close() }
                let studio = Studio(desk: try mac.desk())
                try await prepareLens(studio)
                await studio.desk.refresh()
                studio.prompt = "Private fixture question"
                let submission = Task { await studio.submit(studio.requestReview) }
                await fulfillment(of: [mac.received], timeout: 5)
                let held = try XCTUnwrap(mac.held)
                let id = try XCTUnwrap(studio.desk.pendingID)
                studio.selectProject("other")
                XCTAssertEqual(studio.desk.selected, "demo")
                XCTAssertEqual(studio.desk.pendingID, id)
                let glasses = studio.glasses
                try await waitUntil { glasses.displayActive && glasses.cardsDelivered > 0 }
                let before = glasses.cardsDelivered
                held.reply(200, mac.receipt(for: id))
                await submission.value
                try await waitUntil { glasses.displayActive && glasses.cardsDelivered > before }
                if unpair {
                    // Emulate the callback from TaskDesk.forget without touching Keychain.
                    studio.desk.onConnect?(nil)
                } else {
                    studio.selectProject("other")
                    XCTAssertEqual(studio.desk.selected, "other")
                    XCTAssertNil(studio.desk.current)
                }
                XCTAssertFalse(glasses.displayActive)
                XCTAssertTrue(studio.lensEnabled)
            }

            @MainActor
            func testEnablingLensAfterSubmissionCannotMirrorThePendingAnswer() async throws {
                let mac = try DelayedMac()
                defer { mac.close() }
                let studio = Studio(desk: try mac.desk())
                try await prepareLens(studio)
                await studio.desk.refresh()
                studio.lensEnabled = false
                studio.prompt = "Phone only"
                let submission = Task { await studio.submit(studio.requestReview) }
                await fulfillment(of: [mac.received], timeout: 5)
                let held = try XCTUnwrap(mac.held)
                let id = try XCTUnwrap(studio.desk.pendingID)
                studio.lensEnabled = true
                held.reply(200, mac.receipt(for: id))
                await submission.value
                try await Task.sleep(for: .milliseconds(750))
                XCTAssertEqual(studio.desk.current?.answer, "Saved once")
                XCTAssertEqual(mac.posts, ["/v1/tasks"])
                XCTAssertEqual(studio.glasses.cardsDelivered, 0)
                XCTAssertFalse(studio.glasses.displayActive)
            }

            @MainActor
            func testReconnectingGlassesCannotReceiveAnEarlierAnswer() async throws {
                try await checkLateReplyAfterLensInterruption(disconnect: true)
            }

            @MainActor
            func testTogglingLensOffAndOnCannotRedisplayPendingAnswer() async throws {
                try await checkLateReplyAfterLensInterruption(disconnect: false)
            }

            @MainActor
            private func checkLateReplyAfterLensInterruption(disconnect: Bool) async throws {
                let mac = try DelayedMac()
                defer { mac.close() }
                let studio = Studio(desk: try mac.desk(), speech: Speech(io: SilentSpeechIO()))
                try await prepareLens(studio)
                await studio.desk.refresh()
                let glasses = studio.glasses
                studio.selectCamera(.glasses)
                studio.spoken = true
                studio.prompt = "Private fixture question"
                let submission = Task { await studio.submit(studio.requestReview) }
                await fulfillment(of: [mac.received], timeout: 5)
                let held = try XCTUnwrap(mac.held)
                let id = try XCTUnwrap(studio.desk.pendingID)
                try await waitUntil { glasses.displayActive && glasses.cardsDelivered > 0 }
                if disconnect {
                    glasses.mockPower(false)
                    try await waitUntil { !glasses.connected }
                    glasses.mockPower(true)
                    try await waitUntil { glasses.connected }
                    XCTAssertFalse(studio.canReadReplyAutomatically)
                } else {
                    studio.lensEnabled = false
                    studio.lensEnabled = true
                    XCTAssertTrue(studio.canReadReplyAutomatically, "Lens opt-out leaves voice consent independent.")
                }
                studio.spoken = false // Never start real playback, even if the assertion failed.
                let before = glasses.cardsDelivered
                held.reply(200, mac.receipt(for: id))
                await submission.value
                try await Task.sleep(for: .milliseconds(750))
                XCTAssertEqual(studio.desk.current?.answer, "Saved once")
                XCTAssertEqual(mac.posts, ["/v1/tasks"])
                XCTAssertEqual(glasses.cardsDelivered, before)
                XCTAssertFalse(glasses.displayActive)
            }

            @MainActor
            func testDelayedAnswerStaysOnPhoneAfterBackgroundAndResume() async throws {
                let mac = try DelayedMac()
                defer { mac.close() }
                let studio = Studio(desk: try mac.desk())
                try await prepareLens(studio)
                await studio.desk.refresh()
                studio.prompt = "Private fixture question"
                let submission = Task { await studio.submit(studio.requestReview) }
                await fulfillment(of: [mac.received], timeout: 5)
                let held = try XCTUnwrap(mac.held)
                let id = try XCTUnwrap(studio.desk.pendingID)
                let glasses = studio.glasses
                try await waitUntil { glasses.displayActive && glasses.cardsDelivered > 0 }
                studio.goPrivate()
                let before = glasses.cardsDelivered
                await studio.resume()
                held.reply(200, mac.receipt(for: id))
                await submission.value
                XCTAssertEqual(studio.desk.current?.answer, "Saved once")
                XCTAssertNil(studio.desk.pendingID)
                XCTAssertEqual(mac.posts, ["/v1/tasks"])
                try await Task.sleep(for: .milliseconds(750))
                XCTAssertTrue(studio.lensEnabled && glasses.connected)
                XCTAssertEqual(glasses.cardsDelivered, before, "A late answer must stay on the phone.")
                XCTAssertFalse(glasses.displayActive)
            }

            @MainActor
            func testNewForegroundAnswerCanBeClearedFromPhoneAndLens() async throws {
                let mac = try DelayedMac()
                defer { mac.close() }
                let studio = Studio(desk: try mac.desk())
                try await prepareLens(studio)
                studio.goPrivate()
                await studio.resume()
                studio.prompt = "New foreground question"
                let submission = Task { await studio.submit(studio.requestReview) }
                await fulfillment(of: [mac.received], timeout: 5)
                let held = try XCTUnwrap(mac.held)
                let id = try XCTUnwrap(studio.desk.pendingID)
                let glasses = studio.glasses
                try await waitUntil { glasses.displayActive && glasses.cardsDelivered > 0 }
                let before = glasses.cardsDelivered
                held.reply(200, mac.receipt(for: id))
                await submission.value
                XCTAssertEqual(studio.desk.current?.answer, "Saved once")
                try await waitUntil { glasses.displayActive && glasses.cardsDelivered > before }
                studio.clearResult()
                XCTAssertNil(studio.desk.current)
                XCTAssertFalse(glasses.displayActive)
                XCTAssertTrue(studio.lensEnabled)
            }

            @MainActor
            func testColdRecoveryKeepsReviewAndAnswerOnPhone() async throws {
                let mac = try DelayedMac()
                defer { mac.close() }
                let studio = Studio(desk: try mac.desk(recoverReview: true))
                try await prepareLens(studio)
                let glasses = studio.glasses
                await studio.resume()
                XCTAssertEqual(studio.desk.current?.status, .review)
                try await Task.sleep(for: .milliseconds(750))
                XCTAssertEqual(glasses.cardsDelivered, 0, "A restored review must not open the lens.")
                mac.saved = true
                await studio.desk.refresh()
                XCTAssertEqual(studio.desk.current?.answer, "Saved once")
                XCTAssertNil(studio.desk.pendingID)
                XCTAssertTrue(mac.posts.isEmpty)
                try await Task.sleep(for: .milliseconds(750))
                XCTAssertTrue(studio.lensEnabled && glasses.connected)
                XCTAssertEqual(glasses.cardsDelivered, 0, "A restored answer must not open the lens.")
                XCTAssertFalse(glasses.displayActive)
            }
        #endif

        @MainActor
        func testQueuedRemovalWithdrawsPendingReplyBeforeTheActorCallback() async throws {
            let center = NotificationCenter()
            try await withDelayedAnswer(notifications: center) { studio, _ in
                center.post(
                    name: AVAudioSession.routeChangeNotification, object: nil,
                    userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
                XCTAssertFalse(studio.canReadReplyAutomatically)
            } afterReply: { _, io in
                XCTAssertEqual(io.playbacks, 0)
            }
        }

        @MainActor
        func testQueuedResetBeforeNewSubmissionKeepsFreshPlaybackConsent() async throws {
            let center = NotificationCenter()
            try await withDelayedAnswer(notifications: center, beforeSubmit: {
                center.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
            }) { studio, _ in
                XCTAssertTrue(studio.canReadReplyAutomatically)
            } afterReply: { studio, io in
                XCTAssertEqual(io.playbacks, 1)
                XCTAssertTrue(studio.speech.playingPrivately)
            }
        }

        @MainActor
        func testRequiringHeadphonesWithdrawsPendingPhoneConsent() async throws {
            try await withDelayedAnswer(onPhone: true) { studio, _ in
                studio.useHeadset = true
                studio.useHeadset = false
                XCTAssertFalse(studio.canReadReplyAutomatically)
            } afterReply: { _, io in
                XCTAssertEqual(io.playbacks, 0)
            }
        }

        @MainActor
        func testRequiringHeadphonesStopsOngoingPhoneSpeech() async throws {
            try await withDelayedAnswer(onPhone: true) { _, _ in } afterReply: { studio, io in
                XCTAssertTrue(studio.speech.speaking && io.active)
                studio.useHeadset = true
                XCTAssertFalse(studio.speech.speaking || io.active)
            }
        }

        @MainActor
        func testHeadsetSwapAndReturnWithdrawsConsentForDelayedSpeech() async throws {
            try await withDelayedAnswer { studio, io in
                io.privateOutputs = ["B"]
                studio.speech.routeChanged()
                io.privateOutputs = ["A"]
                studio.speech.routeChanged()
            } afterReply: { _, io in
                XCTAssertEqual(io.playbacks, 0)
            }
        }

        @MainActor
        func testReplacedHeadsetBlocksDelayedSpeechWithoutNotification() async throws {
            try await withDelayedAnswer { _, io in
                // The new output is already visible before iOS delivers the route event.
                io.privateOutputs = ["B"]
            } afterReply: { _, io in
                XCTAssertEqual(io.playbacks, 0)
            }
        }

        @MainActor
        func testReconnectedHeadsetRequiresExplicitPlaybackForDelayedReply() async throws {
            try await withDelayedAnswer { studio, io in
                io.privateOutputs = nil
                io.privateOutputs = ["A"]
                // By the time the removal is reported, the old headset is back.
                studio.speech.routeChanged(removed: true)
            } afterReply: { studio, io in
                XCTAssertEqual(io.playbacks, 0)
                io.privateOutputs = nil
                studio.speech.speak("Fixture", headphones: studio.replyNeedsHeadset)
                XCTAssertEqual(io.playbacks, 0, "Read aloud must not fall back to the speaker.")
                io.privateOutputs = ["B"]
                studio.speech.routeChanged()
                XCTAssertEqual(io.playbacks, 0)
                studio.speech.speak("Fixture", headphones: studio.replyNeedsHeadset)
                XCTAssertEqual(io.playbacks, 1)
            }
        }

        @MainActor
        func testInterruptionSilencesDelayedReply() async throws {
            try await withDelayedAnswer { studio, _ in
                studio.speech.interrupted()
            } afterReply: { _, io in
                XCTAssertEqual(io.playbacks, 0)
            }
        }

        @MainActor
        func testUnchangedHeadsetPlaysDelayedReplyOnce() async throws {
            try await withDelayedAnswer { studio, _ in
                studio.speech.routeChanged()
            } afterReply: { _, io in
                XCTAssertEqual(io.playbacks, 1)
            }
        }

        @MainActor
        private func withDelayedAnswer(
            onPhone: Bool = false,
            notifications: NotificationCenter? = nil,
            beforeSubmit: @escaping @MainActor () -> Void = {},
            whileWaiting: (Studio, SilentSpeechIO) -> Void,
            afterReply: (Studio, SilentSpeechIO) -> Void
        ) async throws {
            let mac = try DelayedMac()
            defer { mac.close() }
            let io = SilentSpeechIO()
            let studio = Studio(desk: try mac.desk(), speech: Speech(io: io, notifications: notifications))
            let original = (studio.spoken, studio.useHeadset, studio.lensEnabled)
            defer {
                studio.speech.stop()
                studio.desk.pause()
                (studio.spoken, studio.useHeadset, studio.lensEnabled) = original
            }
            // Leave the default private route in place unless testing the handset.
            if onPhone { io.privateOutputs = nil }
            studio.useHeadset = false
            studio.lensEnabled = false
            studio.spoken = true
            await studio.desk.refresh()
            studio.prompt = "Private fixture question"
            let submission = Task {
                beforeSubmit()
                await studio.submit(studio.requestReview)
            }
            await fulfillment(of: [mac.received], timeout: 5)
            let held = try XCTUnwrap(mac.held)
            let id = try XCTUnwrap(studio.desk.pendingID)
            XCTAssertTrue(studio.canReadReplyAutomatically)
            whileWaiting(studio, io)
            XCTAssertEqual(io.playbacks, 0)
            held.reply(200, mac.receipt(for: id))
            await submission.value
            XCTAssertEqual(studio.desk.current?.answer, "Saved once")
            XCTAssertNil(studio.desk.pendingID)
            XCTAssertEqual(mac.posts, ["/v1/tasks"])
            XCTAssertEqual(studio.replyNeedsHeadset, !onPhone)
            afterReply(studio, io)
        }

        @MainActor
        func testPreBackgroundLookupCannotRestoreReviewAfterOfflineResume() async throws {
            let mac = try DelayedMac()
            defer { mac.close() }
            let desk = try mac.desk(recoverReview: true)
            defer { desk.pause() }
            mac.delayNextRead = true
            let previous = Task { await desk.refresh() }
            await fulfillment(of: [mac.reading], timeout: 5)
            let stale = try XCTUnwrap(mac.heldRead)
            desk.pause()
            mac.offline = true
            await desk.resume()
            stale.reply(200, mac.review)
            await previous.value
            XCTAssertFalse(desk.connected)
            XCTAssertNotNil(desk.problem)
            XCTAssertNil(desk.current)
            XCTAssertEqual(desk.pendingID, mac.id)
            mac.offline = false
            mac.saved = true
            await desk.checkConnection()
            XCTAssertEqual(desk.current?.answer, "Saved once")
            XCTAssertTrue(mac.posts.isEmpty)
        }

        @MainActor
        func testReconnectingCannotApproveBeforeFreshLookup() async throws {
            try await checkDecisionDuringLookup(afterOutage: true)
        }

        @MainActor
        func testManualRefreshCannotApproveBeforeFreshLookup() async throws {
            try await checkDecisionDuringLookup(afterOutage: false)
        }

        @MainActor
        func testRecoveredIdenticalDraftRejectsPreOutageApproval() async throws {
            let mac = try DelayedMac()
            defer { mac.close() }
            let desk = try mac.desk(recoverReview: true)
            defer { desk.pause() }
            await desk.refresh()
            let original = try XCTUnwrap(desk.review)
            mac.offline = true
            await desk.refresh()
            XCTAssertFalse(desk.connected)
            XCTAssertNil(desk.review)
            mac.offline = false
            await desk.checkConnection()
            XCTAssertEqual(desk.review?.job, original.job)
            mac.rejectWrites = true
            await desk.decide(original, approve: true)
            XCTAssertTrue(mac.posts.isEmpty, "A decision captured before the outage reached the Mac.")
        }

        @MainActor
        func testRecoveredDraftRejectsOldCancelButton() async throws {
            let mac = try DelayedMac()
            defer { mac.close() }
            let desk = try mac.desk(recoverReview: true)
            defer { desk.pause() }
            await desk.refresh()
            let original = try XCTUnwrap(desk.review)
            desk.pause()
            await desk.resume()
            XCTAssertEqual(desk.review?.job, original.job)
            mac.rejectWrites = true
            await desk.cancel(original)
            XCTAssertTrue(mac.posts.isEmpty, "A pre-background Cancel reached the Mac.")
        }

        @MainActor
        func testFreshCancelStillStopsRecoveredDraft() async throws {
            let mac = try DelayedMac()
            defer { mac.close() }
            let desk = try mac.desk(recoverReview: true)
            defer { desk.pause() }
            await desk.refresh()
            desk.pause()
            await desk.resume()
            let action = try XCTUnwrap(desk.pendingAction)
            let cancellation = Task { await desk.cancel(action) }
            await fulfillment(of: [mac.received], timeout: 5)
            let held = try XCTUnwrap(mac.held)
            held.reply(200, #"{"id":"\#(mac.id)","projectId":"demo","status":"cancelled","progress":"Task cancelled"}"#)
            await cancellation.value
            XCTAssertEqual(mac.posts, ["/v1/tasks/" + mac.id + "/cancel"])
            XCTAssertEqual(desk.current?.status, .cancelled)
            XCTAssertNil(desk.review)
            XCTAssertNil(desk.pendingID)
        }

        @MainActor
        func testForegroundedDraftRejectsPreBackgroundDecline() async throws {
            let mac = try DelayedMac()
            defer { mac.close() }
            let desk = try mac.desk(recoverReview: true)
            defer { desk.pause() }
            await desk.refresh()
            let original = try XCTUnwrap(desk.review)
            desk.pause()
            await desk.resume()
            XCTAssertEqual(desk.review?.job, original.job)
            mac.rejectWrites = true
            await desk.decide(original, approve: false)
            XCTAssertTrue(mac.posts.isEmpty, "A decision captured before backgrounding reached the Mac.")
        }

        @MainActor
        private func checkDecisionDuringLookup(afterOutage: Bool) async throws {
            let mac = try DelayedMac()
            defer { mac.close() }
            let desk = try mac.desk(recoverReview: true)
            defer { desk.pause() }
            await desk.refresh()
            let original = try XCTUnwrap(desk.review)
            if afterOutage {
                mac.offline = true
                await desk.refresh()
                XCTAssertFalse(desk.connected)
                mac.offline = false
            }
            mac.delayNextRead = true
            mac.rejectWrites = true
            let checking = Task { await desk.refresh() }
            await fulfillment(of: [mac.reading], timeout: 5)
            let read = try XCTUnwrap(mac.heldRead)
            XCTAssertTrue(desk.checking)
            XCTAssertNil(desk.review)
            if afterOutage { XCTAssertFalse(desk.connected) }
            await desk.decide(original, approve: true)
            read.reply(200, mac.receipt)
            await checking.value
            XCTAssertTrue(mac.posts.isEmpty)
            XCTAssertEqual(desk.current?.answer, "Saved once")
            XCTAssertNil(desk.pendingID)
            XCTAssertFalse(desk.checking)
            XCTAssertTrue(desk.connected)
        }

        @MainActor
        func testCancelledManualLookupCannotStrandAPendingTask() async throws {
            let mac = try DelayedMac()
            defer { mac.close() }
            let desk = try mac.desk(recoverReview: true)
            defer { desk.pause() }
            mac.delayNextRead = true
            let cancelled = Task { await desk.refresh() }
            await fulfillment(of: [mac.reading], timeout: 5)
            cancelled.cancel()
            await cancelled.value
            XCTAssertEqual(desk.pendingID, mac.id)
            XCTAssertNil(desk.current)
            mac.saved = true
            await desk.checkConnection()
            XCTAssertEqual(desk.current?.answer, "Saved once")
            XCTAssertNil(desk.pendingID)
            XCTAssertTrue(mac.posts.isEmpty)
        }

        @MainActor
        func testBackgroundDropsDraftAndRequiresFreshReviewAfterOfflineResume() async throws {
            let mac = try DelayedMac()
            defer { mac.close() }
            let desk = try mac.desk(recoverReview: true)
            defer { desk.pause() }
            await desk.refresh()
            let review = try XCTUnwrap(desk.review)
            let job = review.job
            XCTAssertNotNil(job.approval)
            desk.pause()
            XCTAssertNil(desk.current, "Drop cached review contents while backgrounded.")
            XCTAssertEqual(desk.pendingID, mac.id)
            mac.offline = true
            await desk.resume()
            XCTAssertFalse(desk.connected)
            XCTAssertNil(desk.current, "An unavailable Mac cannot confirm that a review is still current.")
            XCTAssertTrue(desk.pending)
            await desk.decide(review, approve: true)
            mac.offline = false
            await desk.checkConnection()
            XCTAssertEqual(desk.current, job)
            XCTAssertEqual(desk.pendingID, mac.id)
            XCTAssertTrue(mac.posts.isEmpty)
        }

        @MainActor
        func testApprovalCompletedInBackgroundRecoversOnRelaunchWithoutReplay() async throws {
            let mac = try DelayedMac()
            defer { mac.close() }
            let first = try mac.desk(recoverReview: true)
            await first.refresh()
            let review = try XCTUnwrap(first.review)
            XCTAssertEqual(review.job.status, .review)
            first.onJob = { _ in XCTFail("The backgrounded phone must not announce a result.") }
            let approval = Task { await first.decide(review, approve: true) }
            await fulfillment(of: [mac.received], timeout: 5)
            let held = try XCTUnwrap(mac.held)
            first.pause()
            mac.saved = true
            held.reply(200, mac.savedReceipt)
            await approval.value
            XCTAssertEqual(first.pendingID, mac.id, "The receipt has not reached a foreground user yet.")

            let reopened = try mac.desk()
            await reopened.refresh()
            XCTAssertEqual(reopened.current?.id, mac.id)
            XCTAssertEqual(reopened.current?.status, .completed)
            XCTAssertEqual(reopened.current?.answer, mac.savedAnswer)
            XCTAssertNil(reopened.pendingID)
            XCTAssertEqual(mac.receiptReads, 1)
            XCTAssertEqual(mac.posts, ["/v1/tasks/" + mac.id + "/review"])
        }

        @MainActor
        func testRejectionAfterBackgroundAndResumeCannotRestorePrivateDraft() async throws {
            let mac = try DelayedMac()
            defer { mac.close() }
            let studio = Studio(desk: try mac.desk())
            await studio.desk.refresh()
            studio.prompt = "Private fixture question"
            studio.draft = true
            let submission = Task { await studio.submit(studio.requestReview) }
            await fulfillment(of: [mac.received], timeout: 5)
            let held = try XCTUnwrap(mac.held)
            studio.goPrivate()
            await studio.resume()
            XCTAssertTrue(studio.prompt.isEmpty)
            XCTAssertFalse(studio.draft)
            held.reply(409, #"{"error":"This project is busy."}"#)
            await submission.value
            XCTAssertEqual(studio.desk.problem, "This project is busy.")
            XCTAssertNil(studio.desk.pendingID)
            XCTAssertNil(studio.desk.current)
            XCTAssertTrue(studio.prompt.isEmpty, "A late rejection must not restore private text.")
            XCTAssertFalse(studio.draft)
            XCTAssertEqual(mac.posts, ["/v1/tasks"])
        }
    }
#endif
