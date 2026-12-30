#if DEBUG && targetEnvironment(simulator)
    import Combine
    import XCTest
    import WebRTC
    @testable import CodexDisplay

    /// Run "npm run test:ios -- --tailnet --live-task" in server/. A local
    /// WebRTC peer and mock glasses drive one read-only ask to real Codex.
    final class LiveTaskTests: XCTestCase {
        @MainActor
        func testApprovedLiveTask() async throws {
            let path = URL.documentsDirectory.appendingPathComponent(".testGateway")
            guard Bundle.main.bundleIdentifier?.hasPrefix("app.codexdisplay.bridge") == true,
                FileManager.default.fileExists(atPath: path.path)
            else { throw XCTSkip("Use npm run test:ios -- --tailnet --live-task in server/.") }
            let fixture = try JSONDecoder().decode(LiveGatewayTests.Fixture.self, from: Data(contentsOf: path))
            try FileManager.default.removeItem(at: path)
            guard Vault.load("mac") == nil, Vault.load("live") == nil,
                UserDefaults.standard.object(forKey: "pendingTask") == nil
            else { return XCTFail("Expected a fresh simulator test bundle.") }

            let remote = LocalConference()
            let route = SilentRoute()
            route.headsetConnected = true
            let studio = Studio(live: LiveController(newAudio: { route }))
            let desk = studio.desk
            let glasses = studio.glasses
            addTeardownBlock { await glasses.removeMock() }
            defer {
                studio.goPrivate()
                remote.close()
                try? Vault.save(nil, as: "live")
                try? Vault.save(nil, as: "mac")
            }

            do {
                try await desk.pair(address: fixture.address, code: fixture.code)
                try await exercise(studio, fixture: fixture, remote: remote)
            } catch {
                // Do not log URLs, credentials, SDP or the contents of the task.
                XCTFail("Live task failed, error code \((error as NSError).code).")
            }

            do {
                let saved = try XCTUnwrap(desk.credential)
                try studio.forgetLive()
                try await desk.forget()
                XCTAssertTrue(Vault.load("mac") == nil && Vault.load("live") == nil)
                do {
                    _ = try await MacBridge(saved.endpoint, token: saved.token).projects()
                    XCTFail("The revoked test pairing could still read projects.")
                } catch BridgeError.unauthorized {}
            } catch {
                XCTFail("Could not verify pairing revocation, error code \((error as NSError).code).")
            }
        }

        @MainActor
        private func exercise(_ studio: Studio, fixture: LiveGatewayTests.Fixture, remote: LocalConference) async throws {
            let desk = studio.desk
            guard desk.connected, desk.projects.count == 1, desk.project?.id == "project-1",
                desk.project?.name == "Demo", desk.credential?.endpoint.pin != nil
            else { return XCTFail("Expected only the temporary Demo project on a pinned Mac.") }
            try studio.connectLive(address: "", token: fixture.token, throughMac: true)
            let provider = Task { try await fixture.answer(using: remote) }
            defer { provider.cancel() }
            await studio.startCall()
            guard studio.live.isConnected else { return XCTFail("Live handshake failed.") }
            try await provider.value

            let glasses = studio.glasses
            let finder = studio.finder
            let track = try XCTUnwrap(remote.video)
            let frames = FrameCounter()
            track.add(frames)
            defer { track.remove(frames) }
            await glasses.enableMock()
            guard glasses.connected, glasses.mockDisplay != nil else { return XCTFail("No simulated Display.") }
            studio.spoken = false
            studio.lensEnabled = false
            studio.selectCamera(.glasses)
            guard finder.source == .glasses else { return XCTFail("Glasses camera unavailable.") }
            await finder.start()
            try await waitUntil { finder.image != nil }
            await finder.startSharing().value
            try await waitUntil { frames.count >= 2 }

            let request =
                "Read Welcome.md with the project tools. Give the exact project marker, the heading and all items "
                + "on the attached board in one short line in English."
            let delegation = "board"
            remote.transcript(request, at: 100)
            remote.delegate(delegation, at: 300)
            try await waitUntil { studio.proposal }
            XCTAssertEqual(studio.prompt, request)
            XCTAssertTrue(finder.sharing && studio.live.videoEnabled)
            XCTAssertNil(finder.snapshot)
            XCTAssertNil(desk.current)
            XCTAssertFalse(desk.pending)
            XCTAssertTrue(remote.reports.isEmpty)

            // Explicitly select a frame captured after the proposal arrived.
            let preview = try XCTUnwrap(finder.image)
            try await waitUntil { finder.image != nil && finder.image !== preview }
            let selected = try XCTUnwrap(finder.image)
            await finder.take().value
            XCTAssertTrue(finder.snapshot === selected)
            XCTAssertEqual(finder.origin, "Glasses")
            XCTAssertFalse(finder.active || finder.sharing || glasses.streaming || studio.live.videoEnabled)
            XCTAssertTrue(studio.live.isConnected)
            guard studio.proposal, studio.canAsk, studio.prompt == request, !studio.draft,
                finder.snapshot != nil, desk.current == nil, !desk.pending
            else { return XCTFail("Expected a read-only review with the still and spoken request.") }
            // The lens was off through the proposal. Only a submission progress
            // card can satisfy this check before we send another audio event.
            let beforeProgress = glasses.cardsDelivered
            studio.lensEnabled = true
            await studio.submit(studio.requestReview, shareWithLive: true)
            let pending = try XCTUnwrap(desk.pendingID)
            XCTAssertFalse(studio.proposal)
            XCTAssertTrue(studio.prompt.isEmpty)
            XCTAssertNil(finder.snapshot)
            XCTAssertNil(finder.origin)
            try await waitUntil { glasses.displayActive && glasses.cardsDelivered > beforeProgress }
            guard desk.pendingID == pending else { return XCTFail("No lens update while the task was running.") }
            remote.transcript("Are you still there?", at: 4000)
            remote.transcript("I'm here.", at: 4400, assistant: true)
            try await waitUntil { studio.question == "Are you still there?" && studio.reply == "I'm here." }
            XCTAssertEqual(desk.pendingID, pending)
            XCTAssertEqual(desk.current?.id, pending)
            XCTAssertTrue(remote.reports.isEmpty)
            XCTAssertTrue(studio.live.isConnected)

            // Clear both the progress card and the queued transcript without
            // withdrawing permission for this request's lens response.
            studio.clearLens()
            XCTAssertFalse(glasses.displayActive)
            var cardsAtCompletion: Int?
            let observation = desk.$current.sink { job in
                if job?.status == .completed { cardsAtCompletion = glasses.cardsDelivered }
            }
            defer { observation.cancel() }
            for _ in 0..<250 {
                guard desk.pending, desk.problem == nil, desk.current?.status != .review else { break }
                try await Task.sleep(for: .milliseconds(500))
            }
            // Keep the task, frame and reply out of XCTest logs. Report only
            // the failed stage and which fixed fixture checks did not match.
            guard let job = desk.current, job.id == pending, job.projectId == "project-1"
            else { return XCTFail("The original Live task was missing or changed.") }
            guard job.status == .completed, job.approval == nil, let answer = job.answer
            else {
                return XCTFail("Expected a read-only reply. State \(job.status.rawValue), connected \(desk.connected), problem \(desk.problem != nil).")
            }
            let expected = ["Aurora 42", "Sunday", "water", "map", "jacket"]
            let missing = expected.filter { !answer.localizedCaseInsensitiveContains($0) }
            guard missing.isEmpty else { return XCTFail("Missing fixture terms \(missing).") }
            XCTAssertNil(desk.pendingID)
            let baseline = try XCTUnwrap(cardsAtCompletion)
            try await waitUntil { glasses.displayActive && glasses.cardsDelivered > baseline }
            try await waitUntil { !remote.reports.isEmpty }
            guard let report = remote.reports.first, report.delegation_id == delegation,
                report.content?.contains(answer) == true
            else { return XCTFail("The shared answer did not reach the original Live delegation.") }

            remote.transcript(answer, at: 8000, assistant: true)
            try await waitUntil { studio.reply == answer }
            XCTAssertFalse(finder.active || finder.sharing || studio.live.videoEnabled)
            studio.endCall()
            try await waitUntil { studio.live.usageConfirmed }
            XCTAssertEqual(remote.reports.map(\.delegation_id), [delegation])
            XCTAssertFalse(glasses.displayActive)
        }
    }
#endif
