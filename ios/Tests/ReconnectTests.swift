#if DEBUG
    import AVFoundation
    import XCTest
    @testable import CodexDisplay

    /// A lost POST can be recovered by ID. The decline fixture returns a direct receipt.
    /// No credentials or traffic leave this in-process URL transport.
    private final class LostResponse: URLProtocol {
        static let challenge = UUID().uuidString.lowercased()
        static let lock = NSLock()
        static var submissions = 0
        static var approvals = 0

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            guard let url = request.url else { return }
            let method = request.httpMethod ?? ""
            let route = url.lastPathComponent
            let jobID = url.pathComponents.dropFirst(3).first ?? ""
            let status: Int
            let body: String
            if method == "POST", route == "review", url.host == "decline.invalid" {
                status = 200
                body = #"{"id":"\#(jobID)","projectId":"demo","status":"cancelled","progress":"Draft declined"}"#
            } else if method == "POST" {
                Self.lock.withLock {
                    if route == "review" { Self.approvals += 1 } else { Self.submissions += 1 }
                }
                status = route == "review" ? 502 : 504
                body = "<html>Gateway unavailable</html>"
            } else if route == "projects" {
                status = 200
                body = #"{"projects":[{"id":"demo","name":"Demo"}]}"#
            } else if UUID(uuidString: jobID) != nil {
                status = 200
                if Self.lock.withLock({ Self.approvals > 0 }) {
                    body =
                        #"{"id":"\#(jobID)","projectId":"demo","status":"completed","progress":"Saved and verified Demo/CodexDisplay-\#(jobID).md","answer":"Saved and verified Demo/CodexDisplay-\#(jobID).md\n\nSample"}"#
                } else {
                    body =
                        #"{"id":"\#(jobID)","projectId":"demo","status":"review","progress":"Review once","approval":{"id":"\#(Self.challenge)","content":"Sample","destination":"Demo/CodexDisplay-\#(jobID).md","expiresAt":"2090-01-01T00:00:00Z"}}"#
                }
            } else {
                status = 404
                body = #"{"error":"missing"}"#
            }
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    final class RecoveryRoute: URLProtocol {
        @MainActor static var handlers: [String: (URLRequest) -> (Int, String)] = [:]
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            Task { @MainActor in
                guard let url = request.url, let host = url.host, let handler = Self.handlers[host] else {
                    client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
                    return
                }
                let (status, body) = handler(request)
                let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(body.utf8))
                client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    final class ReconnectTests: XCTestCase {
        private enum FaultLocation { case projects, unknownLookup, missingTask, rejectedProject }

        @MainActor
        func testProjectListNotFoundPreservesPendingReceiptUntilReconnect() async throws {
            try await checkRecoveryRoute(.projects)
        }

        @MainActor
        func testUnknownTaskRoutePreservesPendingReceiptUntilReconnect() async throws {
            try await checkRecoveryRoute(.unknownLookup)
        }

        @MainActor
        func testMissingTaskLookupClearsPendingIDWithWarning() async throws {
            try await checkRecoveryRoute(.missingTask)
        }

        @MainActor
        func testProjectUnavailableRejectsSubmissionWithoutLeavingPendingID() async throws {
            try await checkRecoveryRoute(.rejectedProject)
        }

        @MainActor
        private func checkRecoveryRoute(_ failure: FaultLocation) async throws {
            let host = UUID().uuidString.lowercased() + ".invalid"
            let id = UUID().uuidString.lowercased()
            let storage = try FixturePreferences()
            let prefs = storage.defaults
            if failure != .rejectedProject { prefs.set(id, forKey: "pendingTask") }
            defer {
                RecoveryRoute.handlers.removeValue(forKey: host)
                storage.close()
            }
            var requests = [String]()
            let projects = "GET /v1/projects"
            let lookup = "GET /v1/tasks/" + id
            let missing = #"{"error":"No task in this session."}"#
            RecoveryRoute.handlers[host] = { request in
                let route = (request.httpMethod ?? "") + " " + (request.url?.path ?? "")
                requests.append(route)
                if route == projects {
                    // The task error on a different route must not retire a receipt.
                    if failure == .projects && requests.count == 1 { return (404, missing) }
                    return (200, #"{"projects":[{"id":"demo","name":"Demo"}]}"#)
                }
                if failure == .rejectedProject && route == "POST /v1/tasks" {
                    return (404, #"{"error":"Project unavailable."}"#)
                }
                guard route == lookup else {
                    XCTFail("A recovery check must only read projects and the original task.")
                    return (500, "")
                }
                if failure == .missingTask { return (404, missing) }
                if failure == .unknownLookup && requests.count == 2 { return (404, #"{"error":"Unknown route."}"#) }
                return (200, #"{"id":"\#(id)","projectId":"demo","status":"completed","progress":"Saved","answer":"Saved once"}"#)
            }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [RecoveryRoute.self]
            let auth = Credential(endpoint: try Endpoint("https://" + host), token: "fixture")
            let desk = TaskDesk(testCredential: auth, session: URLSession(configuration: config), preferences: prefs)
            var lost = 0
            desk.onLostTask = { lost += 1 }
            await desk.resume()
            switch failure {
            case .rejectedProject:
                await desk.submit(text: "Synthetic request", image: nil, draft: false)
                XCTAssertEqual(requests, [projects, "POST /v1/tasks"])
                XCTAssertTrue(desk.connected)
                XCTAssertFalse(desk.pending)
                XCTAssertNil(desk.current)
                XCTAssertEqual(desk.problem, "Project unavailable.")
            case .missingTask:
                XCTAssertEqual(requests, [projects, lookup])
                XCTAssertTrue(desk.connected)
                XCTAssertNil(desk.current)
                XCTAssertNil(desk.pendingID)
                XCTAssertEqual(lost, 1)
                XCTAssertTrue(desk.problem?.contains("Review the destination") == true)
            case .projects, .unknownLookup:
                let first = failure == .projects ? [projects] : [projects, lookup]
                XCTAssertEqual(requests, first)
                XCTAssertFalse(desk.connected)
                XCTAssertNil(desk.current)
                XCTAssertEqual(desk.pendingID, id)
                XCTAssertEqual(lost, 0)
                await desk.checkConnection()
                XCTAssertEqual(requests, first + [projects, lookup])
                XCTAssertEqual(desk.current?.id, id)
                XCTAssertEqual(desk.current?.answer, "Saved once")
                XCTAssertNil(desk.pendingID)
                XCTAssertNil(desk.problem)
                XCTAssertEqual(lost, 0)
            }
        }

        @MainActor
        func testDeclineAfterReviewRecordsCancellationWithoutAnotherResult() async throws {
            try await checkDecline(splitTrials: false)
        }

        @MainActor
        func testLateReviewAndDeclineStayOutOfNextTrial() async throws {
            try await checkDecline(splitTrials: true)
        }

        @MainActor
        private func checkDecline(splitTrials: Bool) async throws {
            let storage = try FixturePreferences()
            let prefs = storage.defaults
            defer { storage.close() }
            LostResponse.lock.withLock { LostResponse.approvals = 0 }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [LostResponse.self]
            let auth = Credential(endpoint: try Endpoint("https://decline.invalid"), token: "fixture")
            let desk = TaskDesk(testCredential: auth, session: URLSession(configuration: config), preferences: prefs)
            let studio = Studio(desk: desk)
            defer { withExtendedLifetime(studio) {} }
            let log = studio.log
            log.start()
            defer {
                desk.pause()
                log.stop()
            }
            await desk.refresh()
            await desk.submit(text: "Synthetic draft", image: nil, draft: true)
            if splitTrials {
                log.stop()
                XCTAssertTrue(log.report.contains("Task submitted"))
                log.start()
            }
            await desk.checkConnection()
            let review = try XCTUnwrap(desk.review)
            XCTAssertEqual(review.job.status, .review)
            await desk.decide(review, approve: false)
            XCTAssertEqual(desk.current?.status, .cancelled)
            XCTAssertEqual(log.entries.filter { $0.label.hasPrefix("Time to task result") }.count, splitTrials ? 0 : 1)
            XCTAssertEqual(log.entries.filter { $0.label == "Task cancelled" }.count, splitTrials ? 0 : 1)
            if splitTrials {
                XCTAssertTrue(log.entries.contains { $0.label == "Mac online" })
                await desk.submit(text: "New trial", image: nil, draft: true)
                await desk.checkConnection()
                XCTAssertEqual(log.entries.filter { $0.label.hasPrefix("Time to task result") }.count, 1)
            }
        }

        @MainActor
        func testSpokenReplyOnlyTimesCurrentUtteranceOnceAfterPlaybackStarts() async {
            let speech = Speech()
            let synth = AVSpeechSynthesizer()
            let cancelled = AVSpeechUtterance(string: "Cancelled")
            let current = AVSpeechUtterance(string: "Current")
            let started = expectation(description: "Speech started")
            started.assertForOverFulfill = true
            var starts = [Double]()
            // Drive the delegate directly without asking iOS to play any sound.
            speech.trackPlayback(cancelled) { _ in XCTFail("A stopped utterance emitted a timing.") }
            speech.speechSynthesizer(synth, didStart: cancelled)
            speech.stop()
            speech.trackPlayback(current) { time in
                starts.append(time)
                started.fulfill()
            }
            XCTAssertTrue(starts.isEmpty)
            let lower = ProcessInfo.processInfo.systemUptime
            speech.speechSynthesizer(synth, didStart: cancelled)
            speech.speechSynthesizer(synth, didStart: current)
            speech.speechSynthesizer(synth, didStart: current)
            let upper = ProcessInfo.processInfo.systemUptime
            await fulfillment(of: [started], timeout: 2)
            XCTAssertEqual(starts.count, 1)
            XCTAssertTrue(starts.allSatisfy { (lower...upper).contains($0) })
            speech.stop()
        }

        @MainActor
        func testDelayedGlassesAnswerCannotMoveToSpeakerOrAutoplayAfterBackground() async throws {
            let storage = try FixturePreferences()
            let prefs = storage.defaults
            defer { storage.close() }
            LostResponse.lock.withLock { LostResponse.approvals = 0 }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [LostResponse.self]
            let auth = Credential(endpoint: try Endpoint("https://fixture.invalid"), token: "fixture")
            let desk = TaskDesk(testCredential: auth, session: URLSession(configuration: config), preferences: prefs)
            let studio = Studio(desk: desk, speech: Speech(io: SilentSpeechIO()))
            let previous = (studio.spoken, studio.useHeadset)
            defer { (studio.spoken, studio.useHeadset) = previous }
            studio.useHeadset = false
            studio.spoken = true
            await desk.refresh()
            studio.finder.select(.glasses)
            studio.prompt = "Synthetic delayed request"
            await studio.submit(studio.requestReview)
            XCTAssertNotNil(desk.pendingID)
            studio.selectCamera(.phone)
            XCTAssertFalse(studio.headset)
            XCTAssertTrue(studio.replyNeedsHeadset, "A delayed glasses reply must stay private after switching to iPhone.")
            XCTAssertTrue(studio.canReadReplyAutomatically)
            studio.goPrivate()
            await studio.resume()
            XCTAssertFalse(studio.canReadReplyAutomatically, "Returning to the app must not start playback.")
            let restored = Studio(desk: desk)
            XCTAssertTrue(restored.replyNeedsHeadset)
            XCTAssertFalse(restored.canReadReplyAutomatically)
            desk.pause()
        }

        @MainActor
        func testLostSubmissionAndApprovalRecoverByIDWithoutReplay() async throws {
            let storage = try FixturePreferences()
            let prefs = storage.defaults
            defer { storage.close() }
            LostResponse.lock.withLock {
                LostResponse.submissions = 0
                LostResponse.approvals = 0
            }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [LostResponse.self]
            let credentials = Credential(endpoint: try Endpoint("https://fixture.invalid"), token: "fixture")
            let original = TaskDesk(
                testCredential: credentials, session: URLSession(configuration: config), preferences: prefs)
            await original.refresh()
            XCTAssertTrue(original.connected)
            await original.submit(text: "Synthetic private prompt", image: Data([1, 2, 3]), draft: true)
            XCTAssertFalse(original.connected)
            let id = try XCTUnwrap(original.pendingID)
            XCTAssertEqual(prefs.persistentDomain(forName: storage.name)?.keys.sorted(), ["pendingTask"])
            original.pause()
            let reopened = TaskDesk(
                testCredential: credentials, session: URLSession(configuration: config), preferences: prefs)
            await reopened.checkConnection()
            let job = try XCTUnwrap(reopened.current)
            XCTAssertEqual(job.status, .review)
            XCTAssertEqual(job.id, id)
            await reopened.submit(text: "Second attempt", image: nil, draft: false)
            XCTAssertNil(reopened.problem)
            let review = try XCTUnwrap(reopened.review)
            XCTAssertEqual(review.job, job)
            await reopened.decide(review, approve: true)
            XCTAssertFalse(reopened.connected)
            XCTAssertEqual(reopened.pendingID, id)
            await reopened.checkConnection()
            XCTAssertEqual(reopened.current?.id, id)
            XCTAssertEqual(reopened.current?.status, .completed)
            XCTAssertNil(reopened.pendingID)
            await reopened.decide(review, approve: true)
            XCTAssertEqual(LostResponse.lock.withLock { LostResponse.submissions }, 1)
            XCTAssertEqual(LostResponse.lock.withLock { LostResponse.approvals }, 1)
            reopened.pause()
            XCTAssertNil(reopened.current)
        }
    }
#endif
