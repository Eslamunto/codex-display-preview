#if DEBUG && !targetEnvironment(simulator)
    import Combine
    import Darwin
    import UIKit
    import XCTest
    @testable import CodexDisplay

    /// Opt-in, physical-device only. The disposable service has a separate port,
    /// project and one-use invitation. Never use the owner's stored credentials.
    final class PhoneBridgeTests: XCTestCase {
        private struct Fixture: Decodable {
            let address, code, marker: String
            let approval: Bool
            let outage: Bool?
        }

        @MainActor
        func testPrivateDemoRoundTrip() async throws {
            try await exercise(approval: false)
        }

        @MainActor
        func testPrivateDemoApprovalRecovery() async throws {
            try await exercise(approval: true)
        }

        @MainActor
        func testPrivateDemoDuringListenerOutage() async throws {
            try await exercise(approval: false, outage: true)
        }

        @MainActor
        func testPrivateDemoReviewDuringListenerOutage() async throws {
            try await exercise(approval: true, outage: true)
        }

        @MainActor
        private func exercise(approval: Bool, outage: Bool = false) async throws {
            let file = URL.cachesDirectory.appendingPathComponent(".cv-phone-probe.json")
            guard let raw = getenv("CV_PHONE_FIXTURE") else {
                throw XCTSkip("Use the private iPhone test harness.")
            }
            let data = Data(bytes: raw, count: strlen(raw))
            guard unsetenv("CV_PHONE_FIXTURE") == 0, !FileManager.default.fileExists(atPath: file.path) else {
                return XCTFail("Could not isolate the one-time invitation.")
            }
            var phase = "invitation"
            do {
                let fixture = try JSONDecoder().decode(Fixture.self, from: data)
                let link = URLComponents(string: fixture.address)
                guard fixture.approval == approval, (fixture.outage ?? false) == outage,
                    link?.scheme == "https", link?.port == 18787, let host = link?.host,
                    host.wholeMatch(of: #/100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d{1,3}\.\d{1,3}/#) != nil
                else { return XCTFail("This test requires a dedicated Tailscale fixture.") }
                let pair = try PairDetails(fixture.address, code: fixture.code)
                phase = "unauthenticated access"
                let anonymous = MacBridge(pair.endpoint)
                do {
                    _ = try await anonymous.projects()
                    return XCTFail("Project listing was available before pairing.")
                } catch BridgeError.unauthorized {}
                phase = "temporary phone pairing"
                let auth = try await anonymous.pair(pair.code)
                let client = MacBridge(auth.endpoint, token: auth.token)
                let projects = try await client.projects()
                guard projects == [Project(id: "project-1", name: "Demo")] else {
                    return XCTFail("Expected only the disposable Demo.")
                }
                let storage = try FixturePreferences()
                let defaults = storage.defaults
                defer { storage.close() }
                let session = NetworkGuard(endpoint: auth.endpoint).session()
                defer { session.invalidateAndCancel() }
                let first = TaskDesk(testCredential: auth, session: session, preferences: defaults)
                defer { first.pause() }
                await first.refresh()
                guard first.connected else { return XCTFail("Private project unavailable.") }
                phase = "generated image"
                let label = approval ? "APPROVED" : "MINT 73"
                let frame = UIGraphicsImageRenderer(size: CGSize(width: 384, height: 160)).jpegData(
                    withCompressionQuality: 0.95
                ) { context in
                    UIColor.white.setFill()
                    context.fill(CGRect(x: 0, y: 0, width: 384, height: 160))
                    (label as NSString).draw(
                        at: CGPoint(x: 30, y: 36),
                        withAttributes: [
                            .foregroundColor: UIColor.black, .font: UIFont.boldSystemFont(ofSize: approval ? 48 : 66),
                        ])
                }
                phase = "initial acknowledgement"
                let request =
                    approval
                    ? "Read Welcome.md. Draft a short checklist with the exact project marker and the words rain jacket."
                    : "Read Welcome.md using the project tools. Reply with only its project marker and the text in this image."
                await first.submit(text: request, image: frame, draft: approval)
                guard let id = first.current?.id, first.pendingID == id, first.current?.answer == nil,
                    first.connected == outage, (first.problem == nil) == outage
                else { return XCTFail("Unexpected submission state or missing task ID.") }
                var reviewed: TaskDesk.PendingAction?
                if approval {
                    phase = "recover review"
                    await first.checkConnection()
                    try await waitForResult(first)
                    guard let review = first.review, let job = first.current, job == review.job,
                        job.id == id, job.status == .review, first.connected,
                        job.projectId == "project-1", let change = job.approval,
                        change.destination == "Demo/CodexDisplay-" + id + ".md",
                        change.content.localizedCaseInsensitiveContains(fixture.marker),
                        change.content.localizedCaseInsensitiveContains("rain jacket")
                    else { return XCTFail("Expected the requested draft in the disposable Demo.") }
                    reviewed = review
                }
                if let reviewed, !outage {
                    let job = reviewed.job
                    // The listener checks that the image alone did not create a file.
                    phase = "interrupted approval before delivery"
                    await first.decide(reviewed, approve: true)
                    guard !first.connected, first.current == job, first.pendingID == id else {
                        return XCTFail("The interrupted approval must stay unresolved.")
                    }
                    await first.decide(reviewed, approve: true)  // offline, must send nothing
                    await first.checkConnection()
                    guard first.connected, first.current == job, first.pendingID == id,
                        let refreshed = first.review, refreshed.id != reviewed.id, refreshed.job == job else {
                        return XCTFail("Expected the exact original draft to require a new decision.")
                    }
                    phase = "lost approval receipt"
                    await first.decide(refreshed, approve: true)
                    guard !first.connected, first.current == job, first.pendingID == id else {
                        return XCTFail("The lost receipt must not announce a successful save.")
                    }
                }
                let second: TaskDesk
                if outage, let reviewed {
                    phase = "review outage"
                    try await checkReviewOutage(first, original: reviewed)
                    second = first
                } else if outage {
                    phase = "listener outage"
                    try await checkOutage(first, id: id)
                    second = first
                } else {
                    first.pause()
                    phase = "unavailable Mac"
                    second = TaskDesk(testCredential: auth, session: session, preferences: defaults)
                    await second.refresh()
                    guard !second.connected, second.pendingID == id, second.current == nil, second.problem != nil else {
                        return XCTFail("The interrupted lookup must retain the task without inventing a result.")
                    }
                    if !approval {
                        phase = "malformed task receipts"
                        try await checkMalformedReceipts(second, id: id)
                    }
                    phase = "recover by ID"
                    await second.checkConnection()
                }
                defer { second.pause() }
                try await waitForResult(second)
                guard second.connected, let reply = second.current, reply.id == id, second.pendingID == nil,
                    reply.approval == nil, second.review == nil, second.problem == nil
                else { return XCTFail("The recovered task must have the original ID and a final result.") }
                let resultMarker: String
                if let reviewed, let change = reviewed.job.approval {
                    if outage {
                        guard reply.status == .cancelled, reply.answer == nil else {
                            return XCTFail("The verified decline must leave no saved result.")
                        }
                        resultMarker = change.content
                    } else {
                        guard reply.status == .completed, let answer = reply.answer,
                            answer == "Saved and verified " + change.destination + "\n\n" + change.content else {
                            return XCTFail("Receipt did not match the exact reviewed destination and contents.")
                        }
                        resultMarker = answer
                    }
                    await second.decide(reviewed, approve: true)  // stale, must send nothing
                    guard second.current == reply, second.pendingID == nil else {
                        return XCTFail("A stale approval changed the recovered task.")
                    }
                } else {
                    guard !approval, reply.status == .completed, let answer = reply.answer,
                        answer.localizedCaseInsensitiveContains("mint 73"),
                        answer.localizedCaseInsensitiveContains(fixture.marker)
                    else { return XCTFail("The recovered job did not match the generated image and disposable project.") }
                    resultMarker = answer
                }
                phase = "revoke disposable pairing"
                try await client.revoke()
                do {
                    _ = try await client.projects()
                    return XCTFail("Revoked test credentials accepted.")
                } catch BridgeError.unauthorized {}
                if !approval && !outage {
                    phase = "revoked task desk"
                    try await checkRevocation(second)
                }
                phase = "completed task retention"
                guard !FileManager.default.fileExists(atPath: file.path),
                    (defaults.persistentDomain(forName: storage.name) ?? [:]).isEmpty,
                    reply.approval == nil
                else { return XCTFail("A completed request left an invitation, draft or pending preference.") }
                let counts = try RestartCache.inspectRoots(
                    roots: [
                        .cachesDirectory, .libraryDirectory.appendingPathComponent("Preferences"), .temporaryDirectory,
                    ],
                    markers: [
                        Data(fixture.marker.utf8), Data(request.utf8), Data(resultMarker.utf8), Data(auth.token.utf8),
                        frame, frame.base64EncodedData(),
                    ])
                let inspected = counts.reduce(0, +)
                guard counts.count == 3, inspected > 0 else { return XCTFail("No app files checked after success.") }
                print("CVCompleted files=\(inspected) caches=\(counts[0]) preferences=\(counts[1]) temporary=\(counts[2])")
            } catch {
                XCTFail("Physical check failed during \(phase), code \((error as NSError).code).")
            }
        }

        @MainActor
        private func checkMalformedReceipts(_ desk: TaskDesk, id: String) async throws {
            // The bridge replaces two authenticated reads for the original ID.
            // Neither a missing answer nor a premature answer may reach Studio.
            var announced = false
            desk.onJob = { _ in announced = true }
            desk.onStatusRestored = { _ in announced = true }
            desk.onLostTask = { announced = true }
            defer {
                desk.onJob = nil
                desk.onStatusRestored = nil
                desk.onLostTask = nil
            }
            for _ in 0..<2 {
                await desk.checkConnection()
                guard desk.problem == BridgeError.invalid.localizedDescription, !desk.connected,
                    !desk.hasCurrentTaskStatus, desk.pendingID == id, desk.current == nil,
                    desk.pendingAction == nil, desk.review == nil, !announced
                else { throw ServiceError("A malformed task reply changed the pending request.") }
                await desk.submit(text: "Blocked while pending", image: nil, draft: false)
                guard desk.pendingID == id, !announced else {
                    throw ServiceError("The phone replaced an unverified request.")
                }
            }
        }

        @MainActor
        private func checkRevocation(_ desk: TaskDesk) async throws {
            // Revocation came from a separate client. The idle desk must
            // discover it on its own and keep the next request local.
            await desk.checkConnection()
            guard !desk.connected, desk.problem == BridgeError.unauthorized.localizedDescription,
                !desk.hasCurrentTaskStatus, !desk.pending, desk.pendingAction == nil, desk.review == nil
            else { throw ServiceError("The idle desk did not detect revoked access.") }

            var attempted = false
            let submissions = desk.$busy.sink { if $0 { attempted = true } }
            defer { submissions.cancel() }
            await desk.submit(text: "Revoked test", image: nil, draft: false)
            guard !attempted, !desk.connected, !desk.pending else {
                throw ServiceError("The revoked desk attempted a new task.")
            }

            desk.pause()
            await desk.resume()
            guard !desk.connected, desk.problem == BridgeError.unauthorized.localizedDescription,
                !desk.hasCurrentTaskStatus, desk.current == nil, !desk.pending
            else { throw ServiceError("Resume restored revoked access or a stale task.") }
        }

        @MainActor
        private func checkReviewOutage(_ desk: TaskDesk, original: TaskDesk.PendingAction) async throws {
            // Time from the first observation of the review on this phone.
            // The Mac independently stops listening after the next review poll.
            let start = ProcessInfo.processInfo.systemUptime
            let id = original.job.id
            for _ in 0..<180 where desk.connected {
                guard desk.review == original else { throw ServiceError("An unchanged poll replaced the review.") }
                try await Task.sleep(for: .milliseconds(100))
            }
            let detected = ProcessInfo.processInfo.systemUptime
            guard !desk.connected, desk.problem?.contains("Mac unavailable") == true,
                !desk.hasCurrentTaskStatus, desk.review == nil, desk.pendingID == id
            else { throw ServiceError("The review was not suspended on connection loss.") }

            // The server cannot count attempted requests while its port is closed.
            // Observe the client's decision path as well as the server's counters.
            var attempted = false
            let decisions = desk.$busy.sink { if $0 { attempted = true } }
            defer { decisions.cancel() }
            await desk.decide(original, approve: true)
            await desk.cancel(original)
            guard !attempted, !desk.connected, desk.review == nil, desk.pendingID == id
            else { throw ServiceError("The offline action was accepted.") }

            let watcher = Task { await desk.watchConnection() }
            defer { watcher.cancel() }
            for _ in 0..<650 where !desk.connected {
                guard desk.review == nil, desk.pendingID == id else {
                    throw ServiceError("An unverified review appeared before recovery.")
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            let rechecked = ProcessInfo.processInfo.systemUptime
            guard desk.connected, desk.problem == nil, desk.pendingID == id, let fresh = desk.review,
                fresh.job == original.job, fresh.id != original.id
            else { throw ServiceError("Expected a fresh review of the exact same proposal.") }
            await desk.decide(original, approve: true)
            await desk.cancel(original)
            guard !attempted, desk.review == fresh, desk.pendingID == id
            else { throw ServiceError("An old action became valid again after reconnecting.") }
            await desk.decide(fresh, approve: false)
            guard attempted, desk.current?.status == .cancelled, !desk.pending else {
                throw ServiceError("The fresh decline did not complete.")
            }
            print("CVReviewOutage offlineMs=\(Int((detected-start)*1000)) recheckedMs=\(Int((rechecked-start)*1000))")
        }

        @MainActor
        private func checkOutage(_ desk: TaskDesk, id: String) async throws {
            // The initial response was complete. Only the ordinary task poll
            // can discover that the listener has stopped accepting connections.
            let studio = Studio(desk: desk)
            let start = ProcessInfo.processInfo.systemUptime
            guard let pending = desk.pendingAction, pending.job.status == .queued || pending.job.status == .running else {
                throw ServiceError("No acknowledged task.")
            }
            for _ in 0..<160 where desk.connected {
                try await Task.sleep(for: .milliseconds(100))
            }
            let detected = ProcessInfo.processInfo.systemUptime
            guard !desk.connected, desk.problem?.contains("Mac unavailable") == true,
                desk.current?.id == id, desk.current?.answer == nil, desk.pendingID == id,
                !desk.hasCurrentTaskStatus, desk.review == nil
            else { throw ServiceError("No confirmed offline state.") }
            await desk.cancel(pending)  // The client must not cancel an unverified job.
            studio.goPrivate()
            await studio.resume()
            guard !desk.connected, desk.current == nil, desk.pendingID == id,
                desk.problem != nil, !studio.canReadReplyAutomatically, !studio.finder.active
            else { throw ServiceError("Offline resume exposed a stale result.") }

            let watcher = Task { await desk.watchConnection() }
            defer { watcher.cancel() }
            for _ in 0..<650 where !desk.connected {
                guard desk.pendingID == id && desk.current == nil && !studio.result else {
                    throw ServiceError("An unverified result appeared before reconnection.")
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard desk.connected, desk.current?.id == id, desk.problem == nil else {
                throw ServiceError("The foreground watcher did not recover the original task.")
            }
            let restored = ProcessInfo.processInfo.systemUptime
            try await waitForResult(desk)
            guard !studio.canReadReplyAutomatically, !studio.speech.speaking, !studio.glasses.displayActive,
                !studio.finder.sharing, !studio.result
            else { throw ServiceError("Recovery must stay private.") }
            print("CVOutage detectedMs=\(Int((detected-start)*1000)) recoveredMs=\(Int((restored-start)*1000))")
        }

        @MainActor
        private func waitForResult(_ desk: TaskDesk) async throws {
            for _ in 0..<130 where desk.pending && desk.current?.status != .review && desk.problem == nil {
                try await Task.sleep(for: .seconds(1))
            }
        }
    }
#endif
