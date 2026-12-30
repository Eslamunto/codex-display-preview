#if DEBUG
    import XCTest
    @testable import CodexDisplay

    /// A separate transport and preferences domain per test. No Keychain or network.
    @MainActor
    private final class ReceiptMac {
        let host = UUID().uuidString.lowercased() + ".invalid"
        private let storage: FixturePreferences
        var suiteName: String { storage.name }
        var prefs: UserDefaults { storage.defaults }
        let auth: Credential
        let config = URLSessionConfiguration.ephemeral
        let challenge = UUID().uuidString.lowercased()
        var desk: TaskDesk
        var writes = [String]()
        var jobs = [Job]()
        var status = 200
        var name = "Demo"
        var response: ((String) -> Job)?
        var fault: String?

        init(taskScope: UUID? = nil) throws {
            storage = try FixturePreferences()
            auth = Credential(endpoint: try Endpoint("https://" + host), token: "fixture", taskScope: taskScope)
            config.protocolClasses = [RecoveryRoute.self]
            desk = TaskDesk(testCredential: auth, session: URLSession(configuration: config), preferences: storage.defaults)
            RecoveryRoute.handlers[host] = { [weak self] in self?.serve($0) ?? (500, "") }
        }

        func close() {
            desk.pause()
            response = nil
            RecoveryRoute.handlers.removeValue(forKey: host)
            storage.close()
        }

        func start(draft: Bool = false) async throws -> String {
            await desk.refresh()
            status = 503
            await desk.submit(text: "Synthetic private request", image: nil, draft: draft)
            status = 200
            let id = try XCTUnwrap(desk.pendingID)
            XCTAssertEqual(writes, ["/v1/tasks"])
            XCTAssertFalse(desk.connected)
            reopen()
            return id
        }

        func reopen() {
            desk.pause()
            desk = TaskDesk(testCredential: auth, session: URLSession(configuration: config), preferences: prefs)
            desk.onJob = { [weak self] in self?.jobs.append($0) }
        }

        func proposal(_ id: String, project: String = "Demo", text: String = "Synthetic draft", prefix: String = "CodexDisplay",
                      expiry: String = "2090-01-01T00:00:00Z", approval: String? = nil) -> Job {
            Job(id: id, projectId: "demo", status: .review, progress: "Review",
                approval: .init(id: approval ?? challenge, destination: project + "/" + prefix + "-" + id + ".md",
                                content: text, expiresAt: expiry))
        }

        func saved(_ id: String, text: String = "Synthetic draft") -> Job {
            let progress = "Saved and verified Demo/CodexDisplay-" + id + ".md"
            return Job(id: id, projectId: "demo", status: .completed, progress: progress, answer: progress + "\n\n" + text)
        }

        func answer(_ id: String, project: String = "demo") -> Job {
            Job(id: id, projectId: project, status: .completed, progress: "Answer ready", answer: "Verified")
        }

        private func serve(_ request: URLRequest) -> (Int, String) {
            let path = request.url?.path ?? ""
            if path == "/v1/projects" {
                return (200, #"{"projects":[{"id":"demo","name":"\#(name)"},{"id":"other","name":"Other"}]}"#)
            }
            if request.httpMethod == "POST" { writes.append(path) }
            guard let id = desk.pendingID else { return (500, "") }
            if let fault { return (status, fault) }
            guard let job = response?(id), let bytes = try? JSONEncoder().encode(job) else { return (status, "{}") }
            return (status, String(decoding: bytes, as: UTF8.self))
        }
    }

    final class ReceiptTests: XCTestCase {
        @MainActor
        func testFixtureDomainsAreReusedOnlyAfterCleanup() throws {
            let active = try ReceiptMac()
            defer { active.close() }
            active.prefs.set("active", forKey: "pendingTask")

            let previous = try ReceiptMac()
            XCTAssertNotEqual(previous.suiteName, active.suiteName)
            XCTAssertNil(previous.prefs.object(forKey: "pendingTask"))
            previous.prefs.set("previous", forKey: "pendingTask")
            previous.close()
            XCTAssertTrue((previous.prefs.persistentDomain(forName: previous.suiteName) ?? [:]).isEmpty)

            // Simulate a previous run interrupted before it could clear its own domain.
            previous.prefs.set("stale", forKey: "pendingTask")
            defer { previous.prefs.removePersistentDomain(forName: previous.suiteName) }
            let next = try ReceiptMac()
            defer { next.close() }
            XCTAssertEqual(next.suiteName, previous.suiteName)
            XCTAssertNotEqual(next.host, previous.host)
            XCTAssertNil(next.prefs.object(forKey: "pendingTask"))
            next.prefs.set("next", forKey: "pendingTask")
            previous.close()
            XCTAssertEqual(next.prefs.string(forKey: "pendingTask"), "next")
            XCTAssertEqual(active.prefs.string(forKey: "pendingTask"), "active")
        }

        @MainActor
        private func reject(_ mac: ReceiptMac, _ id: String, _ job: Job, file: StaticString = #filePath, line: UInt = #line) async {
            let count = mac.jobs.count
            let writes = mac.writes
            mac.response = { _ in job }
            await mac.desk.refresh()
            XCTAssertFalse(mac.desk.connected, file: file, line: line)
            XCTAssertEqual(mac.desk.pendingID, id, file: file, line: line)
            XCTAssertNil(mac.desk.review, file: file, line: line)
            XCTAssertNil(mac.desk.pendingAction, file: file, line: line)
            XCTAssertEqual(mac.jobs.count, count, file: file, line: line)
            XCTAssertEqual(mac.writes, writes, file: file, line: line)
        }

        @MainActor
        func testInvalidAnswerCannotRetireReceiptOrSpeakProgress() async throws {
            let mac = try ReceiptMac()
            defer { mac.close() }
            let io = SilentSpeechIO()
            let studio = Studio(desk: mac.desk, speech: Speech(io: io))
            let spoken = studio.spoken
            defer { studio.spoken = spoken; studio.goPrivate() }
            studio.spoken = true
            await mac.desk.refresh()
            studio.prompt = "Read a card"
            mac.response = { Job(id: $0, projectId: "demo", status: .completed, progress: "Not an answer") }
            await studio.submit(studio.requestReview)
            XCTAssertEqual(io.playbacks, 0)
            let id = try XCTUnwrap(mac.desk.pendingID)
            await reject(mac, id, Job(id: id, projectId: "demo", status: .completed, progress: "Done", answer: " \n"))
            mac.response = { mac.answer($0) }
            await mac.desk.checkConnection()
            XCTAssertEqual(mac.desk.current?.answer, "Verified")
            XCTAssertEqual(io.playbacks, 1)
            XCTAssertNil(mac.desk.pendingID)
            XCTAssertEqual(mac.writes, ["/v1/tasks"])
        }

        @MainActor
        func testPendingOrCancelledTasksCannotCarryAnswersOrReviews() async throws {
            let mac = try ReceiptMac()
            defer { mac.close() }
            let id = try await mac.start()
            for status in [Job.Status.running, .queued, .cancelled] {
                await reject(mac, id, Job(id: id, projectId: "demo", status: status, progress: "Wait", answer: "Premature"))
                await reject(mac, id, Job(id: id, projectId: "demo", status: status, progress: "Wait", approval: mac.proposal(id).approval))
            }
            mac.response = { Job(id: $0, projectId: "demo", status: .cancelled, progress: "Cancelled") }
            await mac.desk.refresh()
            XCTAssertEqual(mac.desk.current?.status, .cancelled)
            XCTAssertNil(mac.desk.pendingID)
        }

        @MainActor
        func testFailureAndCompletionCannotContradictTheirPayloads() async throws {
            let mac = try ReceiptMac()
            defer { mac.close() }
            let id = try await mac.start()
            await reject(mac, id, Job(id: id, projectId: "demo", status: .completed, progress: "Done", answer: "A", error: "Error"))
            await reject(mac, id, Job(id: id, projectId: "demo", status: .failed, progress: "Error"))
            await reject(mac, id, Job(id: id, projectId: "demo", status: .failed, progress: "Done", error: "Failed"))
            await reject(mac, id, Job(id: id, projectId: "demo", status: .failed, progress: "Error", answer: "A", error: "Error"))
            mac.response = { Job(id: $0, projectId: "demo", status: .failed, progress: "Failed", error: "Failed") }
            await mac.desk.refresh()
            XCTAssertEqual(mac.desk.current?.status, .failed)
            XCTAssertNil(mac.desk.pendingID)
        }

        @MainActor
        func testRelaunchCannotRecoverAnotherAllowedProjectOrTask() async throws {
            let mac = try ReceiptMac()
            defer { mac.close() }
            let id = try await mac.start()
            await reject(mac, id, mac.answer(UUID().uuidString.lowercased()))
            await reject(mac, id, mac.answer(id, project: "other"))
            mac.name = "Replaced"
            await reject(mac, id, mac.answer(id))
            mac.name = "Demo"
            mac.response = { mac.answer($0) }
            await mac.desk.checkConnection()
            XCTAssertEqual(mac.desk.current?.answer, "Verified")
            XCTAssertEqual(mac.writes, ["/v1/tasks"])
        }

        @MainActor
        func testMissingRequestChecksumCannotTurnScopedQuestionIntoFileReview() async throws {
            let mac = try ReceiptMac(taskScope: UUID())
            defer { mac.close() }
            let id = try await mac.start()
            let original = try XCTUnwrap(mac.prefs.dictionary(forKey: "pendingTask"))
            for replacement in [nil, "wrong type"] as [String?] {
                var damaged = original
                damaged["request"] = replacement
                mac.prefs.set(damaged, forKey: "pendingTask")
                mac.reopen()
                await reject(mac, id, mac.proposal(id))
            }
            mac.prefs.set(original, forKey: "pendingTask")
            mac.reopen()
            mac.response = { mac.answer($0) }
            await mac.desk.refresh()
            XCTAssertEqual(mac.desk.current?.answer, "Verified")
            XCTAssertEqual(mac.writes, ["/v1/tasks"])
        }

        @MainActor
        func testAskOnlyCannotBecomeAFileReviewAfterRelaunch() async throws {
            let mac = try ReceiptMac()
            defer { mac.close() }
            let id = try await mac.start()
            await reject(mac, id, mac.proposal(id))
            XCTAssertEqual(mac.writes, ["/v1/tasks"])
        }

        @MainActor
        func testIncompleteOrMisdirectedApprovalCannotOpenReview() async throws {
            let mac = try ReceiptMac()
            defer { mac.close() }
            let id = try await mac.start(draft: true)
            await reject(mac, id, mac.proposal(id, project: "Other"))
            await reject(mac, id, mac.proposal(id, text: " \n"))
            await reject(mac, id, mac.proposal(id, approval: ""))
            await reject(mac, id, mac.proposal(id, expiry: "invalid"))
            await reject(mac, id, mac.proposal(id, expiry: "2020-01-01T00:00:00Z"))
            var mixed = mac.proposal(id)
            mixed.answer = "Unapproved"
            await reject(mac, id, mixed)
            mac.response = { mac.proposal($0) }
            await mac.desk.refresh()
            XCTAssertNotNil(mac.desk.review)
        }

        @MainActor
        func testExistingReviewSurvivesRenameButCannotChangeItsDestination() async throws {
            let mac = try ReceiptMac()
            defer { mac.close() }
            let id = try await mac.start(draft: true)
            let previous = mac.proposal(id, prefix: "CodexVision")
            mac.response = { _ in previous }
            await mac.desk.refresh()
            XCTAssertEqual(mac.desk.review?.job, previous)
            mac.reopen()
            await reject(mac, id, mac.proposal(id))
            mac.response = { _ in previous }
            await mac.desk.refresh()
            XCTAssertEqual(mac.desk.review?.job, previous)
            XCTAssertEqual(mac.writes, ["/v1/tasks"])
        }

        @MainActor
        func testChangedApprovalCannotReplaceOriginalAfterRestart() async throws {
            let mac = try ReceiptMac()
            defer { mac.close() }
            let id = try await mac.start(draft: true)
            mac.response = { mac.proposal($0) }
            await mac.desk.refresh()
            let old = try XCTUnwrap(mac.desk.review)
            mac.reopen()
            await reject(mac, id, mac.proposal(id, text: "Replacement"))
            await reject(mac, id, mac.proposal(id, approval: UUID().uuidString.lowercased()))
            await reject(mac, id, Job(id: id, projectId: "demo", status: .running, progress: "Running"))
            mac.response = { mac.proposal($0) }
            await mac.desk.refresh()
            XCTAssertEqual(mac.desk.review?.job, old.job)
            await mac.desk.decide(old, approve: true)
            XCTAssertEqual(mac.writes, ["/v1/tasks"])
        }

        @MainActor
        func testDraftCannotCompleteBeforeApprovalOrAfterDecline() async throws {
            let mac = try ReceiptMac()
            defer { mac.close() }
            let id = try await mac.start(draft: true)
            await reject(mac, id, mac.saved(id))
            mac.response = { mac.proposal($0) }
            await mac.desk.refresh()
            let review = try XCTUnwrap(mac.desk.review)
            mac.response = { mac.saved($0) }
            await mac.desk.decide(review, approve: false)
            XCTAssertFalse(mac.desk.connected)
            XCTAssertEqual(mac.desk.pendingID, id)
            mac.reopen()
            await reject(mac, id, mac.saved(id))
            mac.response = { Job(id: $0, projectId: "demo", status: .cancelled, progress: "Draft declined") }
            await mac.desk.refresh()
            XCTAssertEqual(mac.desk.current?.status, .cancelled)
            XCTAssertEqual(mac.writes.count, 2)
        }

        @MainActor
        func testLostApprovalRequiresExactDestinationAndContentsAcrossRelaunch() async throws {
            let mac = try ReceiptMac()
            defer { mac.close() }
            let id = try await mac.start(draft: true)
            mac.response = { mac.proposal($0) }
            await mac.desk.refresh()
            let review = try XCTUnwrap(mac.desk.review)
            mac.response = { mac.saved($0, text: "Changed") }
            await mac.desk.decide(review, approve: true)
            XCTAssertFalse(mac.desk.connected)
            XCTAssertEqual(mac.desk.pendingID, id)
            let stored = try XCTUnwrap(mac.prefs.persistentDomain(forName: mac.suiteName))
            XCTAssertEqual(Array(stored.keys), ["pendingTask"])
            let bytes = try PropertyListSerialization.data(fromPropertyList: stored, format: .xml, options: 0)
            for value in ["Synthetic draft", "Demo", "Synthetic private request", mac.challenge] {
                XCTAssertNil(bytes.range(of: Data(value.utf8)))
            }
            mac.reopen()
            await reject(mac, id, mac.saved(id, text: "Still wrong"))
            var wrongPath = mac.saved(id)
            wrongPath.answer = "Saved and verified Other/Test.md\n\nSynthetic draft"
            await reject(mac, id, wrongPath)
            mac.response = { mac.saved($0) }
            await mac.desk.refresh()
            XCTAssertEqual(mac.desk.current, mac.saved(id))
            XCTAssertNil(mac.desk.pendingID)
            XCTAssertTrue((mac.prefs.persistentDomain(forName: mac.suiteName) ?? [:]).isEmpty)
            XCTAssertEqual(mac.writes, ["/v1/tasks", "/v1/tasks/" + id + "/review"])
        }

        @MainActor
        func testPartialTaskPostDoesNotClaimSuccess() async throws {
            let mac = try ReceiptMac()
            defer { mac.close() }
            await mac.desk.refresh()
            mac.status = 206
            mac.response = { mac.answer($0) }
            await mac.desk.submit(text: "Synthetic request", image: nil, draft: false)
            XCTAssertFalse(mac.desk.connected)
            XCTAssertNotNil(mac.desk.pendingID)
            mac.status = 200
            await mac.desk.checkConnection()
            XCTAssertEqual(mac.desk.current?.answer, "Verified")
            XCTAssertEqual(mac.writes, ["/v1/tasks"])
        }

        @MainActor
        func testUnrecognizedWriteFaultCannotForgetAReceiptOrDisplayUpstreamText() async throws {
            let mac = try ReceiptMac()
            defer { mac.close() }
            await mac.desk.refresh()
            mac.status = 409
            mac.fault = #"{"error":"Private upstream detail"}"#
            await mac.desk.submit(text: "Synthetic request", image: nil, draft: false)
            XCTAssertFalse(mac.desk.connected)
            XCTAssertNotNil(mac.desk.pendingID)
            XCTAssertFalse(mac.desk.problem?.contains("Private") == true)
            mac.status = 200
            mac.fault = nil
            mac.response = { mac.answer($0) }
            await mac.desk.checkConnection()
            XCTAssertEqual(mac.desk.current?.answer, "Verified")
            XCTAssertEqual(mac.writes, ["/v1/tasks"])
        }
    }
#endif
