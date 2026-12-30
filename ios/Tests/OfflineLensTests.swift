#if DEBUG && targetEnvironment(simulator)
    import XCTest
    @testable import CodexDisplay

    /// Hold the acknowledgement and first poll independently. No network or Live session.
    private final class LensTransport: URLProtocol {
        @MainActor static var handlers: [String: (LensTransport) -> Void] = [:]

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            Task { @MainActor in
                guard let host = request.url?.host, let handle = Self.handlers[host] else {
                    refuseConnection()
                    return
                }
                handle(self)
            }
        }

        func refuseConnection() {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
        }

        func reply(_ status: Int, _ json: String) {
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(json.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    final class OfflineLensTests: XCTestCase {
        @MainActor
        func testRefusedStatusPollReplacesThinkingCard() async throws {
            try await checkLens(keepCaption: false)
        }

        @MainActor
        func testMissingTaskClearsThinkingCard() async throws {
            try await checkLens(keepCaption: false, missing: true)
        }

        @MainActor
        func testUnchangedTaskReplacesOnlyItsOwnOfflineCard() async throws {
            try await checkLens(keepCaption: false, reconnect: true)
        }

        @MainActor
        func testUnchangedTaskDoesNotReplaceANewerLiveCaption() async throws {
            try await checkLens(keepCaption: true, reconnect: true)
        }

        @MainActor
        func testRefusedPollAndLostTaskLeaveLiveCaptionAlone() async throws {
            try await checkLens(keepCaption: true)
        }

        @MainActor
        private func checkLens(keepCaption: Bool, missing: Bool = false, reconnect: Bool = false) async throws {
            let host = UUID().uuidString.lowercased() + ".invalid"
            let storage = try FixturePreferences()
            let prefs = storage.defaults
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [LensTransport.self]
            let auth = Credential(endpoint: try Endpoint("https://" + host), token: "fixture")
            let desk = TaskDesk(testCredential: auth, session: URLSession(configuration: config), preferences: prefs)
            let studio = Studio(desk: desk)
            let glasses = studio.glasses
            let original = (studio.lensEnabled, studio.spoken)
            addTeardownBlock { @MainActor in
                studio.goPrivate()
                (studio.lensEnabled, studio.spoken) = original
                await glasses.removeMock()
                LensTransport.handlers.removeValue(forKey: host)
                storage.close()
            }
            var submission: LensTransport?
            var poll: LensTransport?
            LensTransport.handlers[host] = { request in
                let route = request.request.url?.path
                if route == "/v1/projects" {
                    request.reply(200, #"{"projects":[{"id":"demo","name":"Demo"}]}"#)
                } else if route == "/v1/tasks", request.request.httpMethod == "POST", submission == nil {
                    submission = request
                } else if let id = desk.pendingID, route == "/v1/tasks/" + id, request.request.httpMethod == "GET" {
                    if poll == nil { poll = request }
                    else if reconnect {
                        request.reply(200, #"{"id":"\#(id)","projectId":"demo","status":"running","progress":"Working"}"#)
                    } else { request.reply(404, #"{"error":"No task in this session."}"#) }
                } else {
                    XCTFail("Unexpected request during status recovery.")
                    request.refuseConnection()
                }
            }
            await glasses.enableMock()
            XCTAssertTrue(glasses.connected, glasses.status)
            studio.lensEnabled = true
            studio.spoken = false
            await desk.refresh()
            studio.prompt = "Synthetic task"
            let sending = Task { await studio.submit(studio.requestReview) }
            try await waitUntil { submission != nil && glasses.displayActive && glasses.cardsDelivered > 0 }
            let id = try XCTUnwrap(desk.pendingID)
            let sent = glasses.cardsDelivered
            submission?.reply(200, #"{"id":"\#(id)","projectId":"demo","status":"running","progress":"Working"}"#)
            await sending.value
            try await waitUntil { poll != nil && glasses.cardsDelivered > sent }
            XCTAssertEqual(desk.current?.status, .running)
            if keepCaption {
                let before = glasses.cardsDelivered
                studio.live.onReply?("Keep this Live caption")
                try await waitUntil { glasses.cardsDelivered > before }
            }
            let before = glasses.cardsDelivered
            if missing {
                poll?.reply(404, #"{"error":"No task in this session."}"#)
                try await waitUntil { desk.pendingID == nil }
                XCTAssertFalse(glasses.displayActive, "The missing task must not leave Thinking on the lens.")
                return
            }
            poll?.refuseConnection()
            try await waitUntil { !desk.connected }
            XCTAssertEqual(desk.pendingID, id)
            if keepCaption {
                await desk.checkConnection()
                XCTAssertEqual(desk.pendingID, reconnect ? id : nil)
                try await Task.sleep(for: .milliseconds(500))
                XCTAssertTrue(glasses.displayActive)
                XCTAssertEqual(glasses.cardsDelivered, before)
            } else {
                for _ in 0..<40 where glasses.cardsDelivered == before {
                    try await Task.sleep(for: .milliseconds(50))
                }
                XCTAssertTrue(glasses.displayActive)
                XCTAssertGreaterThan(glasses.cardsDelivered, before, "Replace stale Thinking with a Mac offline card.")
                if reconnect {
                    let offline = glasses.cardsDelivered
                    await desk.checkConnection()
                    try await waitUntil { glasses.cardsDelivered > offline }
                    XCTAssertTrue(desk.connected)
                    XCTAssertEqual(desk.pendingID, id)
                }
            }
        }
    }
#endif
