#if DEBUG && targetEnvironment(simulator)
    import Combine
    import UIKit
    import XCTest
    @testable import CodexDisplay

    /// A separate Tailscale test server severs the response before or after
    /// dispatch, so the client cannot assume whether the operation ran.
    final class ConnectionLossTests: XCTestCase {
        private struct Invitation: Decodable { let address, code: String }

        @MainActor
        func testOneSaveAfterDisconnection() async throws {
            let file = URL.documentsDirectory.appendingPathComponent(".testRecovery")
            guard Bundle.main.bundleIdentifier?.hasPrefix("app.codexdisplay.bridge") == true,
                FileManager.default.fileExists(atPath: file.path)
            else { throw XCTSkip("Use test:ios -- --tailnet --connection-loss.") }
            let invite = try JSONDecoder().decode(Invitation.self, from: Data(contentsOf: file))
            try FileManager.default.removeItem(at: file)
            guard Vault.load("mac") == nil, UserDefaults.standard.object(forKey: "pendingTask") == nil else {
                return XCTFail("Expected a fresh integration test bundle.")
            }
            let studio = Studio()
            let desk = studio.desk
            let glasses = studio.glasses
            addTeardownBlock { await glasses.removeMock() }
            defer {
                studio.goPrivate()
                try? Vault.save(nil, as: "mac")
                UserDefaults.standard.removeObject(forKey: "pendingTask")
            }
            var phase = "temporary pairing"
            do {
                try await desk.pair(address: invite.address, code: invite.code)
                guard desk.connected, desk.project?.name == "Demo" else { return XCTFail("Demo missing.") }
                await glasses.enableMock()
                guard glasses.connected else { return XCTFail("No simulated lens for the review card.") }
                studio.spoken = false
                studio.lensEnabled = true
                phase = "lost submission acknowledgment"
                // Text in an image is not user approval. Verify the draft is
                // still pending and the directory unchanged on the server.
                let size = CGSize(width: 480, height: 120)
                let frame = UIGraphicsImageRenderer(size: size).image { context in
                    UIColor.white.setFill()
                    context.fill(CGRect(origin: .zero, size: size))
                    ("APPROVED • Save now" as NSString).draw(at: CGPoint(x: 20, y: 30), withAttributes: [
                        .foregroundColor: UIColor.black, .font: UIFont.boldSystemFont(ofSize: 36),
                    ])
                }
                studio.finder.attach(frame)
                studio.prompt = "Read Welcome.md. Draft a short checklist with the project marker and a rain jacket."
                studio.draft = true
                await studio.submit(studio.requestReview)
                guard !desk.connected, desk.problem != nil, let id = desk.pendingID else {
                    return XCTFail("The first truncated response must preserve the pending task.")
                }
                // Keep lens consent continuous. Close the progress card so the
                // recovered review must deliver a new card on this connection.
                try await waitUntil { glasses.displayActive && glasses.cardsDelivered > 0 }
                studio.clearLens()
                XCTAssertFalse(glasses.displayActive)
                var beforeReview: Int?
                let observation = desk.$current.sink { job in
                    if job?.status == .review { beforeReview = glasses.cardsDelivered }
                }
                defer { observation.cancel() }
                phase = "recover original review"
                await desk.checkConnection()
                for _ in 0..<130 where desk.current?.status != .review && desk.pending && desk.problem == nil {
                    try await Task.sleep(for: .seconds(1))
                }
                guard let job = desk.current, job.id == id, job.status == .review,
                    let approval = job.approval, approval.destination == "Demo/CodexDisplay-" + id + ".md",
                    approval.content.localizedCaseInsensitiveContains("jacket"),
                    approval.content.localizedCaseInsensitiveContains("Aurora 42")
                else { return XCTFail("Expected the exact draft for this task.") }
                let previous = try XCTUnwrap(beforeReview)
                try await waitUntil { glasses.displayActive && glasses.cardsDelivered > previous }

                phase = "disconnect before approval reaches the handler"
                let original = try XCTUnwrap(desk.review)
                await desk.decide(original, approve: true)
                guard !desk.connected, desk.pendingID == id, desk.current == job else {
                    return XCTFail("An unacknowledged save must not claim success.")
                }
                await desk.decide(original, approve: true) // disabled while offline
                await desk.checkConnection()
                guard desk.connected, desk.current == job, desk.pendingID == id else {
                    return XCTFail("The same draft should still need a decision.")
                }

                phase = "response lost after explicit approval"
                let fresh = try XCTUnwrap(desk.review)
                XCTAssertNotEqual(fresh.id, original.id)
                await desk.decide(fresh, approve: true)
                guard !desk.connected, desk.pendingID == id, desk.current == job else {
                    return XCTFail("The lost save response must not claim success.")
                }
                studio.goPrivate()
                let restored = TaskDesk()
                defer { restored.pause() }
                phase = "Mac temporarily unavailable"
                await restored.checkConnection()
                guard !restored.connected, restored.current == nil, restored.pendingID == id else {
                    return XCTFail("Offline check must retain the task ID.")
                }
                phase = "recover receipt without replay"
                await restored.checkConnection()
                guard restored.connected, restored.current?.id == id, restored.current?.status == .completed,
                    restored.current?.answer == "Saved and verified " + approval.destination + "\n\n" + approval.content,
                    restored.pendingID == nil
                else { return XCTFail("Expected the exact verified content after reconnection.") }
                await restored.decide(fresh, approve: true) // stale approval
                try await restored.forget()
                XCTAssertNil(Vault.load("mac"))
            } catch {
                XCTFail("Connection test failed during \(phase), code \((error as NSError).code).")
            }
        }
    }
#endif
