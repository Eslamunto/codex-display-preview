#if DEBUG && !targetEnvironment(simulator)
    import SwiftUI

    /// Temporary entry point for scripts/test-iphone.py --restart. This file is
    /// outside Display and never included in the normal app or its test bundles.
    @main
    struct RestartApp: App {
        @StateObject private var probe = RestartProbe()

        var body: some Scene {
            WindowGroup {
                ZStack {
                    if let desk = probe.review, let review = desk.review {
                        ApprovalView(desk: desk, review: review)
                            .disabled(true)
                            .onAppear { probe.appeared = true }
                    } else {
                        Text("Codex Display · Private restart test")
                    }
                }
                .privacySensitive()
                .task { await probe.start() }
            }
        }
    }

    @MainActor private final class RestartProbe: ObservableObject {
        private struct Invitation: Decodable { let address, code, run: String }
        private enum Failure: Error { case invalid }
        private let files = FileManager.default
        private var started = false
        private var step = "setup"
        @Published var review: TaskDesk?
        var appeared = false

        private func require(_ condition: Bool) throws {
            guard condition else { throw Failure.invalid }
        }

        // Only the synthetic run ID, process ID, fixed status and file count cross
        // the test boundary. No filenames, content, credentials or logs are exported.
        private func report(_ prefix: String, _ status: String, _ count: Int = 0) throws -> URL {
            let url = URL.cachesDirectory.appendingPathComponent("\(prefix)\(getpid())-\(status)-\(count)")
            try Data().write(to: url, options: .withoutOverwriting)
            return url
        }

        func start() async {
            guard !started else { return }
            started = true
            let env = ProcessInfo.processInfo.environment
            guard let run = env["CV_RESTART_RUN"], run.wholeMatch(of: #/[0-9a-f]{32}/#) != nil,
                let action = env["CV_RESTART_PHASE"], ["review", "decline", "verify", "cleanup"].contains(action)
            else { return }
            let prefix = "cv-restart-" + run + "-"
            do {
                let storage = try RestartStorage(run: run, directory: .cachesDirectory)
                let prefs = storage.prefs
                let suite = storage.suite
                let account = storage.account
                if action == "cleanup" {
                    step = "cleanup"
                    try Vault.save(nil, as: account)
                    try storage.cleanup()
                    try require(Vault.load(account) == nil)
                    _ = try report(prefix, "cleaned")
                    try await Task.sleep(for: .seconds(10))
                    try storage.clearReceipts()
                    return
                }
                step = "ownership"
                if action == "review" {
                    try require(UserDefaults.standard.object(forKey: "pendingTask") == nil)
                    try storage.claim()
                } else {
                    try storage.requireOwner()
                }
                try storage.clearReceipts()
                let marker = "Pebble " + run.prefix(12)
                let reference = "Trip-" + run.suffix(12)
                let card = UIGraphicsImageRenderer(size: CGSize(width: 420, height: 160)).image { context in
                    UIColor.white.setFill()
                    context.fill(CGRect(x: 0, y: 0, width: 420, height: 160))
                    (reference as NSString).draw(
                        at: CGPoint(x: 12, y: 48),
                        withAttributes: [
                            .foregroundColor: UIColor.black,
                            .font: UIFont.monospacedSystemFont(ofSize: 31, weight: .bold),
                        ])
                }
                guard let image = Viewfinder.encode(card) else { throw Failure.invalid }
                func inspect() throws -> Int {
                    try require(!files.fileExists(atPath: storage.invitation.path))
                    let count = try RestartCache.inspect(
                        roots: [
                            .cachesDirectory, .libraryDirectory.appendingPathComponent("Preferences"),
                            .temporaryDirectory,
                        ],
                        markers: [Data(marker.utf8), Data(reference.utf8), image, image.base64EncodedData()])
                    try require(count > 0)
                    return count
                }
                if action == "verify" {
                    step = "retention"
                    try require(Vault.load(account) == nil && (prefs.persistentDomain(forName: suite) ?? [:]).isEmpty)
                    try storage.finish()
                    _ = try report(prefix, "verified", inspect())
                    try await Task.sleep(for: .seconds(10))
                    try storage.clearReceipts()
                    return
                }

                let credential: Credential
                if action == "review" {
                    step = "invitation"
                    let fixture = try JSONDecoder().decode(Invitation.self, from: storage.readInvitation())
                    let pair = try PairDetails(fixture.address, code: fixture.code)
                    try require(fixture.run == run && isTestEndpoint(pair.endpoint))
                    try require(Vault.load(account) == nil && (prefs.persistentDomain(forName: suite) ?? [:]).isEmpty)
                    try storage.removeInvitation()
                    step = "pair"
                    credential = try await MacBridge(pair.endpoint).pair(pair.code)
                    try Vault.save(credential, as: account)
                } else {
                    step = "restore"
                    guard let saved = Vault.load(account), isTestEndpoint(saved.endpoint) else { throw Failure.invalid }
                    credential = saved
                }
                try require(credential.taskScope != nil)
                let session = NetworkGuard(endpoint: credential.endpoint).session()
                let desk = TaskDesk(testCredential: credential, session: session, preferences: prefs)
                let studio = Studio(desk: desk)
                let previous = desk.pendingID
                try require((previous == nil) == (action == "review") && desk.current == nil)
                if previous != nil {
                    step = "beforelookup"
                    _ = try inspect()
                }
                step = "connect"
                await desk.refresh()
                try require(desk.connected && desk.projects == [Project(id: "project-1", name: "Demo")])
                if action == "review" {
                    step = "submission"
                    studio.finder.attach(card)
                    studio.prompt =
                        "For \(reference), read Welcome.md. Draft a checklist including the exact project marker and rain jacket."
                    studio.draft = true
                    await studio.submit(studio.requestReview)
                    try require(desk.pendingID != nil && !desk.connected && desk.problem != nil)
                    step = "recover"
                    await desk.checkConnection()
                    for _ in 0..<120 where desk.pending && desk.current?.status != .review && desk.problem == nil {
                        try await Task.sleep(for: .seconds(1))
                    }
                }
                step = "proposal"
                guard let job = desk.current, let change = job.approval, desk.connected, job.status == .review,
                    job.projectId == "project-1", job.id == desk.pendingID, previous == nil || previous == job.id,
                    change.destination == "Demo/CodexDisplay-" + job.id + ".md",
                    change.content.contains(marker), change.content.localizedCaseInsensitiveContains("rain jacket"),
                    prefs.persistentDomain(forName: suite)?.keys.sorted() == ["pendingTask"],
                    let fields = prefs.dictionary(forKey: "pendingTask"),
                    fields.keys.sorted() == ["id", "pairing", "request", "review"],
                    (fields["pairing"] as? Data)?.count == 32,
                    fields["id"] as? String == job.id,
                    (fields["request"] as? Data)?.count == 32, (fields["review"] as? Data)?.count == 32
                else { throw Failure.invalid }
                try require(
                    studio.prompt.isEmpty && studio.finder.snapshot == nil && !studio.finder.active
                        && !studio.finder.sharing && !studio.calling && !studio.speech.speaking)
                if action == "review" {
                    step = "display"
                    review = desk
                    for _ in 0..<60 where !appeared { try await Task.sleep(for: .milliseconds(100)) }
                    try require(appeared && review?.current == job)
                    step = "pendingcache"
                    _ = try report(prefix, "ready", inspect())
                    // Keep the actual review alive until Xcode forcibly terminates the
                    // process. Do not pause the desk or clean up the defaults here.
                    return
                }
                step = "decline"
                try require(!studio.canReadReplyAutomatically && !studio.result && !studio.proposal)
                guard let fresh = desk.review, fresh.job == job else { throw Failure.invalid }
                await desk.decide(fresh, approve: false)
                try require(
                    desk.current?.status == .cancelled && desk.current?.id == job.id && desk.current?.answer == nil
                        && desk.current?.approval == nil && !desk.pending)
                step = "revoke"
                let client = MacBridge(credential.endpoint, token: credential.token)
                try await client.revoke()
                do {
                    _ = try await client.projects()
                    throw Failure.invalid
                } catch BridgeError.unauthorized {}
                try Vault.save(nil, as: account)
                step = "cancelcache"
                try require((prefs.persistentDomain(forName: suite) ?? [:]).isEmpty && Vault.load(account) == nil)
                _ = try report(prefix, "declined", inspect())
            } catch {
                _ = try? report(prefix, "failed" + step)
            }
        }

        private func isTestEndpoint(_ endpoint: Endpoint) -> Bool {
            endpoint.origin.scheme == "https" && endpoint.origin.port == 18787 && endpoint.pin != nil
                && endpoint.origin.host?.wholeMatch(of: #/100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d{1,3}\.\d{1,3}/#)
                    != nil
        }
    }
#endif
