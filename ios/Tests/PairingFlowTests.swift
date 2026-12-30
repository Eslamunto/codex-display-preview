#if DEBUG
    import XCTest
    @testable import CodexDisplay

    /// Hold a synthetic reply until the UI has changed state. These requests
    /// never leave URLProtocol and the test store never calls Keychain.
    private final class PairTransport: URLProtocol {
        @MainActor static var handlers: [String: (PairTransport) -> Void] = [:]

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

        func answer(_ status: Int, _ json: String) {
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(json.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    @MainActor
    private final class TestPairing {
        let host = UUID().uuidString.lowercased() + ".invalid"
        let arrived = XCTestExpectation(description: "Pair request arrived")
        var held: PairTransport?
        var posts = 0
        var lists = 0
        var expectTasks = false
        var taskReads = 0
        var taskSubmissions = 0
        var defaults: UserDefaults { storage.defaults }
        var revokes = 0
        var saved = false
        var rejectSave = false
        var rejectCleanup = false
        var offline = false
        var responses = [Int]()
        private let storage: FixturePreferences
        var address: String { "https://" + host }

        init() throws {
            storage = try FixturePreferences()
            PairTransport.handlers[host] = { [weak self] in self?.handle($0) }
        }

        func makeDesk(restoring credential: Credential? = nil) -> TaskDesk {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [PairTransport.self]
            return TaskDesk(testCredential: credential, session: URLSession(configuration: config), preferences: storage.defaults) {
                [weak self] credential in
                if self?.rejectSave == true { throw ServiceError("Test store unavailable") }
                self?.saved = credential != nil
            }
        }

        func close() {
            held?.answer(503, "{}")
            PairTransport.handlers.removeValue(forKey: host)
            storage.close()
        }

        func release() {
            held?.answer(200, #"{"token":"temporary"}"#)
            held = nil
        }

        private func handle(_ request: PairTransport) {
            switch (request.request.httpMethod, request.request.url?.path) {
            case ("POST", "/v1/pair"):
                posts += 1
                if offline {
                    request.client?.urlProtocol(request, didFailWithError: URLError(.cannotConnectToHost))
                } else if !responses.isEmpty {
                    let status = responses.removeFirst()
                    request.answer(status, status == 200 ? #"{"token":"temporary"}"# : #"{"error":"untrusted echo"}"#)
                } else if posts == 1 {
                    held = request
                    arrived.fulfill()
                } else {
                    request.answer(409, "{}")
                }
            case ("POST", "/v1/tasks") where expectTasks:
                taskSubmissions += 1
                request.answer(503, "{}")
            case ("GET", let path?) where expectTasks && path.hasPrefix("/v1/tasks/"):
                taskReads += 1
                request.answer(503, "{}")
            case ("GET", "/v1/projects"):
                lists += 1
                request.answer(200, #"{"projects":[{"id":"demo","name":"Demo"}]}"#)
            case ("DELETE", "/v1/pair"):
                revokes += 1
                request.answer(rejectCleanup ? 503 : 200, #"{"ok":true}"#)
            default:
                XCTFail("Unexpected pairing route")
                request.answer(404, "{}")
            }
        }
    }

    final class PairingFlowTests: XCTestCase {
        private func invite(_ char: Character) -> URL {
            let prefix = "codexdisplay://pair?address=https%3A%2F%2F100.64.0.1%3A8787%23"
            return URL(string: prefix + String(repeating: char, count: 64))!
        }

        @MainActor
        func testFreshPairingDoesNotReadAnOrphanedReceiptAfterInterruptedForget() async throws {
            let mac = try TestPairing()
            mac.expectTasks = true
            defer { mac.close() }
            // The prior Keychain entry was deleted just before the process exited.
            let prior = UUID().uuidString.lowercased()
            mac.defaults.set(prior, forKey: "pendingTask")
            let desk = mac.makeDesk()
            mac.responses = [200, 200]
            mac.rejectSave = true
            do { try await desk.pair(address: mac.address, code: "12345678"); XCTFail("Expected a store failure") }
            catch {}
            XCTAssertEqual(mac.defaults.string(forKey: "pendingTask"), prior)
            XCTAssertEqual(mac.revokes, 1)
            XCTAssertEqual(mac.taskReads, 0)

            mac.rejectSave = false
            try await desk.pair(address: mac.address, code: "01234567")
            XCTAssertEqual(mac.lists, 1)
            XCTAssertEqual(mac.taskReads, 0)
            XCTAssertTrue(desk.connected)
            XCTAssertNil(desk.pendingID)
            XCTAssertNil(mac.defaults.object(forKey: "pendingTask"))
        }

        @MainActor
        func testOldReceiptCannotCrossASecondPairingEvenAfterColdLaunch() async throws {
            let mac = try TestPairing()
            mac.expectTasks = true
            defer { mac.close() }
            mac.responses = [200, 200]
            let original = mac.makeDesk()
            try await original.pair(address: mac.address, code: "12345678")
            await original.submit(text: "Synthetic question", image: nil, draft: false)
            original.pause()
            let id = try XCTUnwrap(original.pendingID)
            let prior = try XCTUnwrap(mac.defaults.dictionary(forKey: "pendingTask"))
            let bytes = try PropertyListSerialization.data(fromPropertyList: prior, format: .xml, options: 0)
            for value in ["temporary", mac.host, "Synthetic question", "Demo"] {
                XCTAssertNil(bytes.range(of: Data(value.utf8)))
            }
            let first = try XCTUnwrap(original.credential)
            let scope = try XCTUnwrap(first.taskScope)
            XCTAssertEqual((prior["pairing"] as? Data)?.count, 32)
            XCTAssertNil(bytes.range(of: Data(scope.uuidString.utf8)))
            let same = mac.makeDesk(restoring: try JSONDecoder().decode(Credential.self, from: JSONEncoder().encode(first)))
            XCTAssertEqual(same.pendingID, id)
            await same.refresh()
            same.pause()
            XCTAssertEqual(mac.taskReads, 1)

            // The same test host issues the same token. A new pairing is still a new session.
            let next = mac.makeDesk()
            try await next.pair(address: mac.address, code: "01234567")
            XCTAssertEqual(mac.taskReads, 1)
            let second = try XCTUnwrap(next.credential)
            next.pause()
            // Model termination after the Keychain write but before preferences removal reached disk.
            mac.defaults.set(prior, forKey: "pendingTask")
            let reopened = mac.makeDesk(restoring: try JSONDecoder().decode(Credential.self, from: JSONEncoder().encode(second)))
            await reopened.refresh()
            XCTAssertNil(reopened.pendingID)
            XCTAssertNil(mac.defaults.object(forKey: "pendingTask"))
            XCTAssertNil(reopened.current)
            XCTAssertTrue(reopened.connected)
            XCTAssertEqual(mac.taskReads, 1)
            XCTAssertEqual(mac.taskSubmissions, 1)

            mac.defaults.set(id, forKey: "pendingTask")
            let afterLegacy = mac.makeDesk(restoring: second)
            await afterLegacy.refresh()
            XCTAssertNil(afterLegacy.pendingID)
            XCTAssertNil(mac.defaults.object(forKey: "pendingTask"))
            XCTAssertEqual(mac.taskReads, 1)
        }

        @MainActor
        func testLegacyPairingStillRecoversItsExistingReceipt() async throws {
            let mac = try TestPairing()
            mac.expectTasks = true
            defer { mac.close() }
            let id = UUID().uuidString.lowercased()
            let old = Credential(endpoint: try Endpoint(mac.address), token: "legacy")
            let legacy = try JSONDecoder().decode(Credential.self, from: JSONEncoder().encode(old))
            mac.defaults.set(id, forKey: "pendingTask")
            let desk = mac.makeDesk(restoring: legacy)
            XCTAssertEqual(desk.pendingID, id)
            await desk.refresh()
            XCTAssertEqual(mac.taskReads, 1)
            XCTAssertEqual(mac.taskSubmissions, 0)
        }

        @MainActor
        func testBackgroundBeforePairReplyDiscardsAndRevokesOnlyTheLateCredential() async throws {
            let mac = try TestPairing()
            defer { mac.close() }
            let desk = mac.makeDesk()
            let attempt = Task { try await desk.pair(address: mac.address, code: "12345678") }
            await fulfillment(of: [mac.arrived], timeout: 4)
            desk.pause()
            await desk.resume()
            mac.release()
            do { try await attempt.value; XCTFail("Backgrounded pairing persisted") } catch {}
            XCTAssertNil(desk.credential)
            XCTAssertFalse(desk.checking)
            XCTAssertFalse(mac.saved)
            XCTAssertEqual(mac.revokes, 1)
            XCTAssertEqual(mac.lists, 0)
            XCTAssertEqual(mac.posts, 1)
        }

        @MainActor
        func testCleanupFailureRequiresRevocationOnMacWithoutSavingOrRetrying() async throws {
            let mac = try TestPairing()
            defer { mac.close() }
            let desk = mac.makeDesk()
            mac.responses = [200]
            mac.rejectSave = true
            mac.rejectCleanup = true
            do { try await desk.pair(address: mac.address, code: "01234567"); XCTFail("Cleanup was not confirmed") }
            catch { XCTAssertTrue(error.localizedDescription.contains("revoke")) }
            await desk.checkConnection()
            XCTAssertFalse(desk.connected || desk.checking || mac.saved)
            XCTAssertNil(desk.credential)
            XCTAssertEqual(mac.posts, 1)
            XCTAssertEqual(mac.revokes, 1)
            XCTAssertEqual(mac.lists, 0)
        }

        @MainActor
        func testCancelledTapAndDuplicateTapCannotSendTwice() async throws {
            let mac = try TestPairing()
            defer { mac.close() }
            let desk = mac.makeDesk()
            let cancelled = Task { try await desk.pair(address: mac.address, code: "12345678") }
            cancelled.cancel()
            do { try await cancelled.value; XCTFail("Cancelled tap accepted") } catch {}
            XCTAssertEqual(mac.posts, 0)
            let first = Task { try await desk.pair(address: mac.address, code: "12345678") }
            await fulfillment(of: [mac.arrived], timeout: 4)
            do { try await desk.pair(address: mac.address, code: "01234567"); XCTFail("Duplicate tap accepted") }
            catch {}
            mac.release()
            try await first.value
            XCTAssertTrue(mac.saved && desk.connected)
            XCTAssertEqual(mac.posts, 1)
            XCTAssertEqual(mac.lists, 1)
        }

        @MainActor
        func testSuspendedPairDoesNotSubmitEvenAfterReturningToForeground() async throws {
            let mac = try TestPairing()
            defer { mac.close() }
            let desk = mac.makeDesk()
            mac.responses = [200]
            desk.pause()
            do { try await desk.pair(address: mac.address, code: "12345678"); XCTFail("Paired while suspended") }
            catch {}
            await desk.resume()
            XCTAssertEqual(mac.posts, 0)
            XCTAssertEqual(mac.lists, 0)
            XCTAssertNil(desk.credential)
            XCTAssertFalse(mac.saved)
        }

        @MainActor
        func testStoreFailureRevokesBeforeRetry() async throws {
            let mac = try TestPairing()
            defer { mac.close() }
            let desk = mac.makeDesk()
            mac.responses = [200, 200]
            mac.rejectSave = true
            do { try await desk.pair(address: mac.address, code: "12345678"); XCTFail("Expected store failure") }
            catch {}
            XCTAssertFalse(mac.saved)
            XCTAssertNil(desk.credential)
            XCTAssertEqual(mac.revokes, 1)
            mac.rejectSave = false
            try await desk.pair(address: mac.address, code: "01234567")
            XCTAssertTrue(mac.saved && desk.connected)
            XCTAssertEqual(mac.posts, 2)
            XCTAssertEqual(mac.lists, 1)
        }

        @MainActor
        func testPairFailuresStayPrivateAndRetryOnlyOnExplicitSubmission() async throws {
            let mac = try TestPairing()
            defer { mac.close() }
            let desk = mac.makeDesk()
            mac.responses = [401, 422, 200]
            mac.offline = true
            for label in ["awake", "expired", "pairing"] {
                do { try await desk.pair(address: mac.address, code: "12345678"); XCTFail("Accepted unavailable Mac") }
                catch {
                    let text = error.localizedDescription
                    XCTAssertTrue(text.localizedCaseInsensitiveContains(label))
                    for raw in [mac.host, "untrusted echo", "12345678"] { XCTAssertFalse(text.contains(raw)) }
                }
                await desk.checkConnection()
                mac.offline = false
                XCTAssertFalse(desk.checking || desk.connected || mac.saved)
                XCTAssertNil(desk.credential)
            }
            XCTAssertEqual(mac.posts, 3)
            XCTAssertEqual(mac.lists, 0)
            try await desk.pair(address: mac.address, code: "01234567")
            XCTAssertTrue(mac.saved && desk.connected)
            XCTAssertEqual(mac.posts, 4)
            XCTAssertEqual(mac.lists, 1)
        }

        @MainActor
        func testMalformedReplacementDisarmsPreviouslyValidInvitation() async throws {
            let mac = try TestPairing()
            defer { mac.close() }
            let studio = Studio(desk: mac.makeDesk(), speech: Speech(io: SilentSpeechIO()))
            await studio.open(invite("a"))
            XCTAssertTrue(studio.settings && studio.pairing.address.hasSuffix("aaaa"))
            await studio.open(URL(string: "codexdisplay://pair?address=invalid")!)
            XCTAssertTrue(studio.pairing.address.isEmpty)
            XCTAssertEqual(mac.posts, 0)
            XCTAssertNil(studio.desk.credential)
        }

        @MainActor
        func testNewLinkEvenWithSameAddressRequiresFreshCodeAndTap() async throws {
            let mac = try TestPairing()
            defer { mac.close() }
            let studio = Studio(desk: mac.makeDesk(), speech: Speech(io: SilentSpeechIO()))
            await studio.open(invite("a"))
            studio.pairing.code = "01234567"
            let first = studio.pairing.revision
            XCTAssertTrue(studio.pairing.ready)
            await studio.open(invite("a"))
            XCTAssertFalse(studio.pairing.ready)
            XCTAssertTrue(studio.pairing.code.isEmpty)
            XCTAssertNotEqual(first, studio.pairing.revision)
            studio.pairing.code = "01234567"
            await studio.open(invite("b"))
            XCTAssertTrue(studio.pairing.code.isEmpty)
            XCTAssertEqual(studio.pairing.fingerprint, "bbbbbbbbbb")
            studio.pairing.code = "01234567"
            do { try await studio.pairMac(revision: first); XCTFail("Old tap used new address") }
            catch {}
            XCTAssertFalse(studio.desk.checking)
            XCTAssertNil(studio.desk.credential)
            XCTAssertEqual(mac.posts, 0)
        }

        @MainActor
        func testDismissOrBackgroundClearsCodeAndDisarmsDelayedTap() async throws {
            let mac = try TestPairing()
            defer { mac.close() }
            let studio = Studio(desk: mac.makeDesk(), speech: Speech(io: SilentSpeechIO()))
            studio.settings = true
            studio.pairing.address = mac.address
            studio.pairing.code = "01234567"
            studio.settings = false
            XCTAssertTrue(studio.pairing.code.isEmpty)
            studio.settings = true
            studio.pairing.code = "01234567"
            let revision = studio.pairing.revision
            studio.goPrivate()
            XCTAssertTrue(studio.pairing.code.isEmpty)
            await studio.resume()
            do { try await studio.pairMac(revision: revision); XCTFail("Stale pairing tap sent") }
            catch {}
            XCTAssertEqual(mac.posts, 0)
        }

        @MainActor
        func testLinkWhilePairingOrPairedDoesNotChangeMacOrDraft() async throws {
            let mac = try TestPairing()
            defer { mac.close() }
            let studio = Studio(desk: mac.makeDesk(), speech: Speech(io: SilentSpeechIO()))
            studio.settings = true
            studio.pairing.address = mac.address
            studio.pairing.code = "01234567"
            let revision = studio.pairing.revision
            let task = Task { try await studio.pairMac(revision: revision) }
            await fulfillment(of: [mac.arrived], timeout: 4)
            XCTAssertTrue(studio.pairing.code.isEmpty)
            await studio.open(invite("a"))
            XCTAssertEqual(studio.pairing.address, mac.address)
            XCTAssertEqual(mac.posts, 1)
            mac.release()
            try await task.value
            studio.settings = false
            studio.prompt = "Synthetic draft"
            studio.draft = true
            let review = studio.requestReview
            await studio.open(invite("b"))
            XCTAssertTrue(studio.pairing.address.isEmpty)
            XCTAssertFalse(studio.settings)
            XCTAssertEqual(studio.desk.credential?.endpoint.origin.host, mac.host)
            XCTAssertEqual(studio.prompt, "Synthetic draft")
            XCTAssertTrue(studio.draft)
            XCTAssertEqual(studio.requestReview, review)
            XCTAssertTrue(studio.desk.connected)
            XCTAssertEqual(mac.posts, 1)
            XCTAssertEqual(mac.revokes, 0)
        }

        func testFinishingEditingUnchangedFieldsKeepsTheConfirmedTapValid() {
            var form = PairingForm()
            let address = "https://100.64.0.1:8787#" + String(repeating: "b", count: 64)
            form.address = address
            form.code = "01234567"
            let tap = form.revision
            // On focus loss SwiftUI can commit the same field value again.
            form.code = "01234567"
            XCTAssertEqual(form.revision, tap)
            form.address = address
            XCTAssertEqual(form.revision, tap)
            XCTAssertTrue(form.ready)
            form.code = "11234567"
            XCTAssertNotEqual(form.revision, tap)
        }

        func testManualAddressDisplaysOnlyValidatedFingerprints() {
            var form = PairingForm()
            let pin = String(repeating: "a", count: 64)
            form.address = "https://100.64.0.1:8787#" + pin
            form.code = "01234567"
            XCTAssertTrue(form.ready)
            XCTAssertEqual(form.fingerprint, "aaaaaaaaaa")
            form.address += "#"
            XCTAssertNil(form.fingerprint)
            XCTAssertFalse(form.ready)
            XCTAssertTrue(form.code.isEmpty)
            form.address = "https://100.64.0.1:8787"
            form.code = "01234567"
            XCTAssertFalse(form.ready)
            XCTAssertNotNil(PairDetails.destinationError(form.address))
            form.address += "#" + String(repeating: "z", count: 64)
            XCTAssertNil(form.fingerprint)
        }

        func testCodeRequiresExactlyEightASCIIDigits() {
            for value in ["12345678\n", "12345678\r", "1234567 ", "١٢٣٤٥٦٧٨", "123456789"] {
                XCTAssertThrowsError(try PairDetails("https://example.invalid", code: value))
            }
            XCTAssertNoThrow(try PairDetails("https://example.invalid", code: "01234567"))
        }
    }
#endif

#if DEBUG
@MainActor
final class ThreadTransportTests: XCTestCase {
    // One POST followed exclusively by reads of the original ticket.
    private func sendReply(_ script: (UUID, UUID) -> [(Int, String)]) async throws -> String {
        let host = UUID().uuidString.lowercased() + ".invalid"
        let endpoint = try Endpoint("https://" + host)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PairTransport.self]
        let id = UUID(), ticket = UUID()
        let path = "/v1/threads/" + id.uuidString.lowercased() + "/replies"
        let responses = script(id, ticket)
        var step = 0
        defer {
            PairTransport.handlers[host] = nil
            XCTAssertEqual(step, responses.count)
        }
        PairTransport.handlers[host] = { transport in
            let request = transport.request
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer voice")
            XCTAssertEqual(request.httpMethod, step == 0 ? "POST" : "GET")
            XCTAssertEqual(request.url?.path, step == 0 ? path : path + "/" + ticket.uuidString.lowercased())
            guard step < responses.count else {
                XCTFail("Unexpected voice request")
                return transport.answer(404, "{}")
            }
            let (status, body) = responses[step]
            step += 1
            transport.answer(status, body)
        }
        let client = MacBridge(endpoint, token: "voice", session: URLSession(configuration: config))
        return try await client.sendReply(id, ticket, "Confirmed")
    }

    func testVoiceRetriesOnlyReceiptReadsAfterTransientFailure() async throws {
        let answer = try await sendReply { id, ticket in
            [(200, #"{"id":"\#(id)","ticket":"\#(ticket)","status":"running"}"#),
             (503, "{}"),
             (200, #"{"id":"\#(id)","ticket":"\#(ticket)","status":"completed","answer":"Saved"}"#)]
        }
        XCTAssertEqual(answer, "Saved")
    }

    func testVoiceConflictRecoversOnlyTheExistingTicket() async throws {
        let answer = try await sendReply { id, ticket in
            [(409, #"{"error":"Open the latest answer and review again."}"#),
             (200, #"{"id":"\#(id)","ticket":"\#(ticket)","status":"completed","answer":"Saved"}"#)]
        }
        XCTAssertEqual(answer, "Saved")
    }

    func testVoiceWriterRejectionNeedsMatchingTicketAndExplicitUnsentStatus() async throws {
        for matching in [true, false] {
            do {
                _ = try await sendReply { id, ticket in
                    let key = matching ? ticket : UUID()
                    return [(503, "{}"),
                            (200, #"{"id":"\#(id)","ticket":"\#(key)","status":"not_sent","reason":"changed","writerActive":true}"#)]
                }
                XCTFail("Accepted a rejected send")
            } catch let error as VoiceReplyError {
                XCTAssertEqual(error, matching ? .writerActive : .unverified)
            }
        }
    }

    func testVoiceDoesNotInferNonDeliveryFromConflictingWriterFlags() async throws {
        for (status, reason) in [("not_sent", "expired"), ("not_sent", "unavailable"), ("failed", "changed")] {
            do {
                _ = try await sendReply { id, ticket in
                    [(200, #"{"id":"\#(id)","ticket":"\#(ticket)","status":"\#(status)","reason":"\#(reason)","writerActive":true}"#)]
                }
                XCTFail("Accepted an inconsistent receipt")
            } catch VoiceReplyError.unverified {}
        }
    }

    func testVoiceMapsOnlyExplicitUnsentReceipts() async throws {
        let cases: [(String, String, VoiceReplyError)] = [
            ("not_sent", "changed", .changed),
            ("not_sent", "unavailable", .unavailable),
            ("not_sent", "expired", .expired),
            ("not_sent", "unknown", .unverified),
            ("failed", "changed", .unverified),
            ("unknown", "expired", .unverified)
        ]
        for (status, reason, expected) in cases {
            do {
                _ = try await sendReply { id, ticket in
                    [(200, #"{"id":"\#(id)","ticket":"\#(ticket)","status":"\#(status)","reason":"\#(reason)"}"#)]
                }
                XCTFail("Accepted a terminal error as an answer")
            } catch let error as VoiceReplyError { XCTAssertEqual(error, expected) }
        }
    }

    func testVoiceConflictWithoutMatchingReceiptStaysUnverified() async throws {
        for failure in 0...2 {
            do {
                _ = try await sendReply { id, ticket in
                    let conflict = (409, #"{"error":"Open the latest answer and review again."}"#)
                    if failure == 0 { return [conflict, (404, #"{"error":"Unavailable."}"#)] }
                    let thread = failure == 1 ? UUID() : id
                    let key = failure == 2 ? UUID() : ticket
                    return [conflict, (200, #"{"id":"\#(thread)","ticket":"\#(key)","status":"completed","answer":"Wrong"}"#)]
                }
                XCTFail("Accepted an unrelated receipt")
            } catch VoiceReplyError.unverified {}
        }
    }

    func testVoiceStopsAfterThreeReceiptRetries() async throws {
        do {
            _ = try await sendReply { _, _ in Array(repeating: (503, "{}"), count: 5) }
            XCTFail("Accepted a missing receipt")
        } catch VoiceReplyError.unverified {}
    }

    func testVoiceFailedReceiptDoesNotAssertNonDelivery() async throws {
        do {
            _ = try await sendReply { id, ticket in
                [(503, "{}"), (200, #"{"id":"\#(id)","ticket":"\#(ticket)","status":"failed"}"#)]
            }
            XCTFail("Accepted an unconfirmed answer")
        } catch VoiceReplyError.failed {}
    }

    func testVoiceInvitationAndRecoverLostReceiptWithoutResubmission() async throws {
        let url = URL(string: "codexdisplay://replies?address=https%3A%2F%2F100.64.1.2%3A8789%23" + String(repeating: "a", count: 64))!
        XCTAssertNil(PairInvite(url, threads: true))
        XCTAssertNotNil(PairInvite(url, threads: true, replies: true))
        let host = UUID().uuidString.lowercased() + ".invalid"
        let endpoint = try Endpoint("https://" + host)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PairTransport.self]
        let id = UUID(), ticket = UUID()
        let path = "/v1/threads/" + id.uuidString.lowercased() + "/replies"
        var posts = 0
        defer { PairTransport.handlers[host] = nil }
        PairTransport.handlers[host] = { transport in
            if transport.request.url!.path == "/v1/replies/pair" {
                transport.answer(200, #"{"token":"voice"}"#)
                return
            }
            XCTAssertEqual(transport.request.value(forHTTPHeaderField:"Authorization"), "Bearer voice")
            if transport.request.httpMethod == "POST" {
                posts += 1
                XCTAssertEqual(transport.request.url!.path, path)
                transport.answer(503, "{}")
            } else {
                XCTAssertEqual(transport.request.url!.path, path + "/" + ticket.uuidString.lowercased())
                transport.answer(200, #"{"id":"\#(id)","ticket":"\#(ticket)","status":"completed","answer":"Saved"}"#)
            }
        }
        let credential = try await MacBridge(endpoint,session:URLSession(configuration:config)).pairThreads("12345678", replies: true)
        let client = MacBridge(endpoint,token:credential.token,session:URLSession(configuration:config))
        let reply = try await client.sendReply(id, ticket, "Confirmed")
        XCTAssertEqual(reply, "Saved")
        XCTAssertEqual(posts, 1)
    }

    func testReadOnlyEndpointsAndMismatchedAnswer() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        let endpoint = try Endpoint("https://" + host)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PairTransport.self]
        let id = UUID()
        var steps = [String]()
        defer { PairTransport.handlers[host] = nil }
        PairTransport.handlers[host] = { transport in
            let path = transport.request.url!.path
            let step = transport.request.httpMethod! + " " + path
            steps.append(step)
            let auth = transport.request.value(forHTTPHeaderField:"Authorization")
            if step == "POST /v1/threads/pair" {
                XCTAssertNil(auth)
                transport.answer(200, #"{"token":"test"}"#)
                return
            }
            XCTAssertEqual(auth, "Bearer test")
            if path == "/v1/threads" {
                transport.answer(200, #"{"threads":[{"id":"\#(id)","title":"Run","project":"Demo","updatedAt":12}]}"#)
            } else if path.hasSuffix(id.uuidString.lowercased()) {
                transport.answer(200, #"{"id":"\#(UUID())","answer":"wrong"}"#)
            } else { transport.answer(200, #"{"ok":true}"#) }
        }
        let credential = try await MacBridge(endpoint,session:URLSession(configuration:config)).pairThreads("12345678")
        let client = MacBridge(endpoint,token:credential.token,session:URLSession(configuration:config))
        let rows = try await client.threads()
        XCTAssertEqual(rows.first?.id,id)
        do {
            _ = try await client.threadAnswer(id)
            XCTFail("Accepted a different thread")
        } catch BridgeError.invalid {}
        try await client.checkThreads()
        try await client.revokeThreads()
        XCTAssertEqual(steps,["POST /v1/threads/pair","GET /v1/threads","GET /v1/threads/" + id.uuidString.lowercased(),
                              "GET /v1/threads/check","DELETE /v1/threads/pair"])
    }
}
#endif
