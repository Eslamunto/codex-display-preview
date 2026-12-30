#if DEBUG
    import XCTest
    @testable import CodexDisplay

    private final class RevokeTransport: URLProtocol {
        @MainActor static var handlers: [String: (RevokeTransport) -> Void] = [:]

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

        func reply(_ status: Int, _ body: String = "{}") {
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    /// Every DELETE fails, including a duplicate. Never remove an actual Keychain item.
    @MainActor
    private final class RevokingMac {
        private let host = UUID().uuidString.lowercased() + ".invalid"
        private let storage: FixturePreferences
        private let challenge = UUID().uuidString.lowercased()
        private let taskID = UUID().uuidString.lowercased()
        private var held: RevokeTransport?
        let deleting = XCTestExpectation(description: "Received revocation")
        let desk: TaskDesk
        private(set) var deletes = 0
        private(set) var reads = 0
        private(set) var posts = 0

        init(review: Bool = false) throws {
            storage = try FixturePreferences()
            if review { storage.defaults.set(taskID, forKey: "pendingTask") }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [RevokeTransport.self]
            let auth = Credential(endpoint: try Endpoint("https://" + host), token: "fixture")
            desk = TaskDesk(testCredential: auth, session: URLSession(configuration: config), preferences: storage.defaults)
            RevokeTransport.handlers[host] = { [weak self] in self?.handle($0) }
        }

        private func handle(_ transport: RevokeTransport) {
            switch (transport.request.httpMethod, transport.request.url?.path ?? "") {
            case ("DELETE", "/v1/pair"):
                deletes += 1
                guard deletes == 1 else { return transport.reply(503) }
                held = transport
                deleting.fulfill()
            case ("GET", "/v1/projects"):
                reads += 1
                transport.reply(200, #"{"projects":[{"id":"demo","name":"Demo"}]}"#)
            case ("GET", "/v1/tasks/" + taskID):
                reads += 1
                transport.reply(200,
                    #"{"id":"\#(taskID)","projectId":"demo","status":"review","progress":"Review","approval":{"id":"\#(challenge)","content":"Draft","destination":"Demo/CodexDisplay-\#(taskID).md","expiresAt":"2090-01-01T00:00:00Z"}}"#)
            case ("POST", _):
                posts += 1
                transport.reply(409, #"{"error":"Unexpected action."}"#)
            default:
                XCTFail("Unexpected request")
                transport.reply(503)
            }
        }

        func failDelete() {
            held?.reply(503)
            held = nil
        }

        func close() {
            failDelete()
            desk.pause()
            RevokeTransport.handlers.removeValue(forKey: host)
            storage.close()
        }
    }

    final class RevokingTests: XCTestCase {
        @MainActor
        private func revoke(_ desk: TaskDesk) async {
            do {
                try await desk.forget()
                XCTFail("The fixture never confirms a revocation")
            } catch {}
        }

        @MainActor
        func testRevocationBlocksSubmissionRefreshAndDuplicateDelete() async throws {
            let mac = try RevokingMac()
            defer { mac.close() }
            let desk = mac.desk
            await desk.refresh()
            XCTAssertTrue(desk.connected)
            let reads = mac.reads
            let attempt = Task { await self.revoke(desk) }
            await fulfillment(of: [mac.deleting], timeout: 5)

            await revoke(desk)
            await desk.refresh()
            await desk.checkConnection()
            await desk.submit(text: "Test", image: nil, draft: false)
            XCTAssertEqual(mac.deletes, 1)
            XCTAssertEqual(mac.reads, reads)
            XCTAssertEqual(mac.posts, 0)
            XCTAssertNil(desk.pendingID)

            mac.failDelete()
            await attempt.value
            XCTAssertNotNil(desk.credential)
            await desk.refresh()
            XCTAssertTrue(desk.hasCurrentTaskStatus)
            XCTAssertEqual(desk.project?.id, "demo")
        }

        @MainActor
        func testRevocationInvalidatesApprovalEvenWhenTheSameReviewReturns() async throws {
            let mac = try RevokingMac(review: true)
            defer { mac.close() }
            let desk = mac.desk
            await desk.refresh()
            let original = try XCTUnwrap(desk.review)
            let attempt = Task { await self.revoke(desk) }
            await fulfillment(of: [mac.deleting], timeout: 5)

            XCTAssertNil(desk.review)
            XCTAssertNil(desk.pendingAction)
            await desk.decide(original, approve: true)
            await desk.cancel(original)
            XCTAssertEqual(mac.posts, 0)

            mac.failDelete()
            await attempt.value
            XCTAssertNotNil(desk.credential)
            XCTAssertEqual(desk.pendingID, original.job.id)
            await desk.refresh()
            let restored = try XCTUnwrap(desk.review)
            XCTAssertEqual(restored.job, original.job)
            XCTAssertNotEqual(restored.id, original.id)
            await desk.decide(original, approve: true)
            XCTAssertEqual(mac.posts, 0)
        }

        @MainActor
        func testNewPairingRequiresFreshReviewEvenForSameProject() async throws {
            let mac = try RevokingMac()
            defer { mac.close() }
            let studio = Studio(desk: mac.desk, speech: Speech(io: SilentSpeechIO()))
            defer { studio.goPrivate() }
            await studio.desk.refresh()
            studio.prompt = "Read the sample"
            let original = studio.requestReview
            let endpoint = try XCTUnwrap(studio.desk.credential?.endpoint)
            // Simulate the connection notifications without changing any saved pairing.
            studio.desk.onConnect?(nil)
            studio.desk.onConnect?(endpoint)
            XCTAssertEqual(studio.desk.project, original.project)
            XCTAssertNotEqual(studio.requestReview, original)
            await studio.submit(original)
            XCTAssertEqual(mac.posts, 0)
            XCTAssertNil(studio.desk.pendingID)
        }
    }
#endif
