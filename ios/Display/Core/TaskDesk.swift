import Combine
import Foundation

@MainActor
final class TaskDesk: ObservableObject {
    @Published private(set) var credential: Credential?
    @Published private(set) var projects = [Project]()
    @Published private(set) var selected = ""
    @Published private(set) var current: Job?
    @Published private(set) var connected = false
    @Published private(set) var busy = false
    @Published var problem: String?
    @Published private var changingPairing = false
    @Published private var refreshID: UUID?
    var checking: Bool { changingPairing || refreshID != nil }
    // A foregrounded app can be waiting for the original POST. Until it
    // returns, there is no evidence that the Mac is online or offline.
    var waitingForMac: Bool { checking || (busy && current == nil) }
    var hasCurrentTaskStatus: Bool {
        guard connected, !checking, problem == nil else { return false }
        guard let pendingID else { return true }
        return current?.id == pendingID && current?.status.pending == true
    }
    // Bind every button to the lookup that supplied its task. Ordinary polls
    // keep the version. A refresh, resume or reconnect starts a new one.
    struct PendingAction: Identifiable, Equatable {
        let id: UUID
        let job: Job
    }
    var pendingAction: PendingAction? {
        guard hasCurrentTaskStatus, !busy, !suspended, let current, current.status.pending,
            current.id == pendingID
        else { return nil }
        return PendingAction(id: version, job: current)
    }
    var review: PendingAction? {
        guard let action = pendingAction, action.job.status == .review, action.job.approval != nil
        else { return nil }
        return action
    }
    private var timer: Task<Void, Never>?
    private var client: MacBridge?
    private var version = UUID()
    private var started: Double?
    // Only a task submitted in this foreground session has a known source.
    private var submittedFrame: (id: String, origin: String)?
    var currentOrigin: String? {
        guard let submittedFrame, current?.id == submittedFrame.id else { return nil }
        return submittedFrame.origin
    }
    private var suspended = false
    var onJob: ((Job) -> Void)?
    var onStatusRestored: ((Job) -> Void)?
    var onLostTask: (() -> Void)?
    var onEvent: ((String) -> Void)?
    var onConnect: ((Endpoint?) -> Void)?
    var onProjectChange: (() -> Void)?
    var project: Project? { projects.first { $0.id == selected } }
    var pending: Bool { current?.status.pending == true || busy || pendingID != nil }
    private var pendingRecord: PendingTask? {
        guard let credential else { return nil }
        return PendingTask(in: preferences, taskScope: credential.taskScope)
    }
    var pendingID: String? { pendingRecord?.id }
    private var preferences = UserDefaults.standard
    private var makeBridge: (Endpoint, String?) -> MacBridge = { MacBridge($0, token: $1) }
    private var savePairing: (Credential?) throws -> Void = { try Vault.save($0, as: "mac") }

    #if DEBUG
        init(testCredential: Credential?, session: URLSession, preferences: UserDefaults,
             save: @escaping (Credential?) throws -> Void = { _ in }) {
            self.preferences = preferences
            savePairing = save
            let config = session.configuration
            makeBridge = { MacBridge($0, token: $1, session: URLSession(configuration: config)) }
            if let testCredential {
                PendingTask.discardUnrelated(in: preferences, for: testCredential)
                credential = testCredential
                client = MacBridge(testCredential.endpoint, token: testCredential.token, session: session)
            }
        }
    #endif

    init() {
        #if DEBUG && !targetEnvironment(simulator)
            // Keep the opt-in local SDK diagnostic probe away from a real pending task.
            if ProcessInfo.processInfo.environment["CV_RETENTION_CHECK"] == "1" { return }
        #endif
        if let saved = Vault.load("mac") {
            PendingTask.discardUnrelated(in: preferences, for: saved)
            credential = saved
            client = MacBridge(saved.endpoint, token: saved.token)
        }
    }

    func pair(address: String, code: String) async throws {
        try await pair(PairDetails(address, code: code))
    }

    func pair(_ details: PairDetails) async throws {
        guard credential == nil, !checking else { throw ServiceError("Disconnect the current Mac before pairing.") }
        guard !suspended else { throw ServiceError("Return to the app and enter a fresh pairing code.") }
        try Task.checkCancellation()
        changingPairing = true
        defer { changingPairing = false }
        let attempt = version
        let auth: Credential
        do {
            auth = try await makeBridge(details.endpoint, nil).pair(details.code)
        } catch BridgeError.unauthorized {
            throw ServiceError("Invalid or expired code. Type pair in the Mac terminal for a new code.")
        } catch is BridgeError {
            // Never echo a server-supplied message in the pairing sheet.
            throw ServiceError("Unexpected pairing response. Check the address and fingerprint on the Mac.")
        } catch {
            throw ServiceError("Pairing unconfirmed. Check that the Mac is awake and the private connection is on. If already paired, type revoke on the Mac before requesting a new code.")
        }
        let fresh = makeBridge(auth.endpoint, auth.token)
        do {
            guard !suspended, attempt == version, !Task.isCancelled else {
                throw ServiceError("Pairing was interrupted. Request a new code on the Mac.")
            }
            try savePairing(auth)
            // An interrupted disconnect can leave a receipt without a credential.
            PendingTask.clear(in: preferences)
        } catch {
            // Even an interrupted client can receive a valid single-use
            // credential. Revoke only this attempt, outside its cancelled task.
            let cleanup = Task { try await fresh.revoke() }
            if case .failure = await cleanup.result {
                throw ServiceError("Pairing was not saved. Type revoke on your Mac before requesting a new code.")
            }
            throw error
        }
        credential = auth
        client = fresh
        onConnect?(auth.endpoint)
        changingPairing = false
        await refresh()
    }

    func forget(localOnly: Bool = false) async throws {
        guard !busy, !checking, !suspended else { throw ServiceError("Wait for the pending request to finish.") }
        // A revoke can race a status poll or an approval presented by an
        // earlier lookup. Close that window before the first suspension.
        changingPairing = true
        defer { changingPairing = false }
        version = UUID()
        timer?.cancel()
        timer = nil
        do {
            if !localOnly, let client { try await client.revoke() }
            try savePairing(nil)
        } catch {
            // An interrupted DELETE may have succeeded. Reconcile by GET
            // before showing the proposal or accepting another decision.
            mark(false)
            let message = "Pairing removal unconfirmed. Reconnect to check the Mac."
            problem = message
            throw ServiceError(message)
        }
        if pendingID != nil { onLostTask?() }
        client = nil
        credential = nil
        projects = []
        selected = ""
        current = nil
        connected = false
        problem = nil
        PendingTask.clear(in: preferences)
        onConnect?(nil)
    }

    /// Probe only while the app is foregrounded. A failed POST is reconciled
    /// by looking up its ID. Neither POSTs nor approvals are repeated here.
    func watchConnection() async {
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(connected ? 15 : 7)) } catch { return }
            await checkConnection()
        }
    }

    func checkConnection() async {
        guard !suspended, let client, !checking, !busy else { return }
        if !connected || (pendingID != nil && (problem != nil || timer == nil)) {
            await refresh()
            return
        }
        // A pending task already has a status poll. A background health
        // check must never take the Send button away from the user.
        guard pendingID == nil else { return }
        version = UUID()
        let old = version
        do {
            let available = try await client.projects()
            guard self.client === client, version == old, !suspended, !Task.isCancelled else { return }
            applyProjects(available)
        } catch {
            if self.client === client, version == old, !suspended, !Task.isCancelled { failed(error) }
        }
    }

    private func applyProjects(_ available: [Project]) {
        guard projects != available else { return }
        let previous = project
        projects = available
        if project == nil { selected = available.first?.id ?? "" }
        // The same ID may now name a different destination. A pending job
        // still belongs to its original receipt and must be reconciled by ID.
        if !pending, previous != project {
            current = nil
            onProjectChange?()
        }
    }

    func selectProject(_ id: String) {
        guard !pending, id != selected, projects.contains(where: { $0.id == id }) else { return }
        clear()
        selected = id
        onProjectChange?()
    }

    func refresh() async {
        guard let client, !checking, !busy, !suspended else { return }
        // A manual refresh supersedes any pending status poll. An old read
        // cannot restore the review or finish a newer foreground refresh.
        version = UUID()
        let old = version
        refreshID = old
        timer?.cancel()
        timer = nil
        defer { if refreshID == old { refreshID = nil } }
        do {
            let available = try await client.projects()
            guard self.client === client, old == version else { return }
            try Task.checkCancellation()
            applyProjects(available)
            // A successful project listing says nothing about an earlier
            // approval. Wait for its original task before allowing decisions.
            if let id = pendingID {
                await lookup(id)
            } else {
                mark(true)
                problem = nil
            }
        } catch {
            if self.client === client, old == version { failed(error) }
        }
    }

    private func mark(_ available: Bool) {
        if connected != available { onEvent?(available ? "Mac online" : "Mac unavailable") }
        connected = available
    }

    private func failed(_ error: Error) {
        if case BridgeError.missing = error {
            if pendingID != nil { onLostTask?() }
            mark(true)
            PendingTask.clear(in: preferences)
            current = nil
            problem = error.localizedDescription + " Review the destination before sending another task."
            timer?.cancel()
            return
        }
        if let bridgeError = error as? BridgeError {
            switch bridgeError {
            case .unauthorized:
                mark(false)
                if !pending {
                    current = nil
                    projects = []
                    selected = ""
                    onProjectChange?()
                }
            case .invalid: mark(false)
            default: break
            }
            problem = bridgeError.localizedDescription
        } else {
            mark(false)
            problem = "Mac unavailable. Reconnect to check task status. No automatic resend."
        }
    }

    func submit(text: String, image: Data?, draft: Bool, origin: String? = nil) async {
        // Ignore a second tap without overwriting the first task's status.
        guard !pending else { return }
        guard !checking, let client, let credential, let project, connected, !suspended else {
            problem = "Connect your Mac and finish any pending task before sending."
            return
        }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.utf16.count <= 12000 else {
            problem = "Use 1 to 12,000 characters."
            return
        }
        let id = UUID().uuidString.lowercased()
        let body = RequestBody(
            id: id, projectId: project.id, text: clean, mode: draft ? "draft" : "ask",
            imageBase64: image?.base64EncodedString())
        version = UUID()
        let v = version
        busy = true
        started = ProcessInfo.processInfo.systemUptime
        problem = nil
        submittedFrame = image == nil ? nil : origin.map { (id, $0) }
        current = Job(id: id, projectId: project.id, status: .queued, progress: "Sending to Mac")
        PendingTask(id: id, project: project, draft: draft, taskScope: credential.taskScope)
            .store(in: preferences)
        if let current { onJob?(current) }
        onEvent?("Task submitted")
        if let image { onEvent?("Media payload · \(image.count) B") }
        defer { busy = false }
        do {
            let job = try await client.create(body)
            guard version == v else { return }
            try receive(job, id: id, project: project.id, source: .submission)
        } catch {
            guard version == v else { return }
            if case BridgeError.rejected = error {
                onLostTask?()
                PendingTask.clear(in: preferences)
                current = nil
            }
            failed(error)
        }
    }

    private func receive(_ job: Job, id: String, project: String?, source: PendingTask.Source) throws {
        guard var record = pendingRecord, record.id == id,
            project == nil || job.projectId == project,
            let target = projects.first(where: { $0.id == job.projectId })
        else { throw BridgeError.invalid }
        try record.verify(job, project: target, source: source)
        // A POST can finish after the user leaves. Keep the pending ID until
        // a foreground client can retrieve the receipt, even across relaunch.
        guard !suspended else { return }
        if job.status == .review { record.store(in: preferences) }
        let recovered = !connected
        mark(true)
        problem = nil
        selected = job.projectId
        let changed = current != job
        current = job
        if !job.status.pending { PendingTask.clear(in: preferences) }
        // A review consumes the result timer. Its later decision still has an outcome.
        if changed && (!job.status.pending || job.status == .review) {
            if job.status == .failed {
                onEvent?("Task failed")
            } else if job.status == .cancelled {
                onEvent?("Task cancelled")
            } else if let started {
                onEvent?("Time to task result · \(Int((ProcessInfo.processInfo.systemUptime - started)*1000)) ms")
            }
            self.started = nil
        }
        // A recovered running job can still have the same text. Replace the
        // offline lens card without attributing a second result to the task.
        if changed { onJob?(job) }
        else if recovered && job.status.pending { onStatusRestored?(job) }
        if job.status.pending { poll(id, delay: job.status == .review ? 5 : 1) } else { timer?.cancel() }
    }

    private func poll(_ id: String, delay: Int) {
        guard !suspended else { return }
        timer?.cancel()
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            await self?.lookup(id)
        }
    }
    private func lookup(_ id: String) async {
        guard let client, !suspended, pendingID == id else { return }
        let v = version
        do {
            let result = try await client.get(id)
            guard version == v, pendingID == id else { return }
            try Task.checkCancellation()
            try receive(result, id: id, project: current?.projectId, source: .lookup)
        } catch {
            guard v == version, pendingID == id else { return }
            failed(error)
        }
    }

    func decide(_ presented: PendingAction, approve: Bool) async {
        await sendDecision(presented, approve: approve)
    }

    func cancel(_ presented: PendingAction) async {
        await sendDecision(presented, approve: nil)
    }

    private func sendDecision(_ presented: PendingAction, approve: Bool?) async {
        guard let client, presented == (approve == nil ? pendingAction : review) else { return }
        let job = presented.job
        version = UUID()
        timer?.cancel()
        busy = true
        defer { busy = false }
        do {
            let next: Job
            let source: PendingTask.Source
            if let approve {
                guard let request = job.approval, job.status == .review, let project, project.id == job.projectId,
                    var record = pendingRecord, record.id == job.id else { throw BridgeError.invalid }
                try record.decide(request, project: project, approve: approve)
                record.store(in: preferences)
                source = approve ? .approval : .decline
                next = try await client.review(job.id, approval: request.id, approve: approve)
            } else {
                source = .cancellation
                next = try await client.cancel(job.id)
            }
            try receive(next, id: job.id, project: job.projectId, source: source)
        } catch { failed(error) }
    }

    func pause() {
        suspended = true
        submittedFrame = nil
        timer?.cancel()
        timer = nil
        // Discard any outstanding GET, including one inside refresh. A POST
        // already in flight must still be reconciled without being repeated.
        if !busy { version = UUID() }
        refreshID = nil
        connected = false
        // A review contains the exact proposed file. Retain only the recovery record
        // across backgrounding. A fresh response must supply the review again.
        current = nil
        problem = nil
    }
    func resume() async {
        suspended = false
        await refresh()
    }
    func clear() {
        if !pending {
            current = nil
            problem = nil
        }
    }
}
