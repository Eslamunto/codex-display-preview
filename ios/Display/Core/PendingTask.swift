import CryptoKit
import Foundation

/// Keep enough information to recognize the original task across a process
/// restart without saving project names, questions, media or proposed files.
struct PendingTask {
    private static let key = "pendingTask"
    let id: String
    private let pairing: Data?
    private var request: Data?
    private var review: Data?
    private var save: Data?

    init(id: String, project: Project, draft: Bool, taskScope: UUID?) {
        self.id = id
        pairing = taskScope.map { Self.digest(id, $0.uuidString) }
        request = Self.scope(id, project, draft: draft)
    }

    init?(in preferences: UserDefaults, taskScope: UUID?) {
        if let legacy = preferences.string(forKey: Self.key) {
            // Older builds saved just the ID. They cannot tell us which
            // mode was requested before the update.
            guard taskScope == nil else { return nil }
            pairing = nil
            id = legacy
            request = nil
        } else if let fields = preferences.dictionary(forKey: Self.key), let task = fields["id"] as? String {
            // Check ownership before any task lookup. A new Keychain write and
            // removal of the old preferences are not a single transaction.
            if let taskScope {
                let expected = Self.digest(task, taskScope.uuidString)
                guard fields["pairing"] as? Data == expected else { return nil }
                pairing = expected
            } else {
                guard fields["pairing"] == nil else { return nil }
                pairing = nil
            }
            id = task
            request = fields["request"] as? Data
            review = fields["review"] as? Data
            save = fields["save"] as? Data
        } else { return nil }
        guard UUID(uuidString: id) != nil else { return nil }
    }

    /// Only a restored, scoped Keychain entry can establish that an old receipt
    /// is unrelated. A temporarily unavailable Keychain must leave it alone.
    static func discardUnrelated(in preferences: UserDefaults, for credential: Credential) {
        guard let scope = credential.taskScope, preferences.object(forKey: key) != nil,
            PendingTask(in: preferences, taskScope: scope) == nil
        else { return }
        clear(in: preferences)
    }

    // A scoped receipt always originated with a request checksum. Losing it
    // must not give an Ask-only task the permissions of a legacy task.
    private var legacy: Bool { pairing == nil && request == nil }

    func store(in preferences: UserDefaults) {
        var fields: [String: Any] = ["id": id]
        fields["pairing"] = pairing
        fields["request"] = request
        fields["review"] = review
        fields["save"] = save
        preferences.set(fields, forKey: Self.key)
    }

    static func clear(in preferences: UserDefaults) {
        preferences.removeObject(forKey: key)
    }

    /// Include byte lengths so field boundaries and exact UTF-8 contents matter.
    private static func digest(_ fields: String...) -> Data {
        var hash = SHA256()
        for value in fields {
            hash.update(data: Data("\(value.utf8.count):".utf8))
            hash.update(data: Data(value.utf8))
        }
        return Data(hash.finalize())
    }

    private static func scope(_ id: String, _ project: Project, draft: Bool) -> Data {
        digest(id, project.id, project.name, draft ? "draft" : "ask")
    }

    private func proposal(_ change: Job.Approval) -> Data {
        Self.digest(id, change.id, change.destination, change.content, change.expiresAt)
    }

    /// Record consent before the POST. It can succeed even when the phone
    /// never receives the reply. A later GET must confirm the exact save.
    mutating func decide(_ change: Job.Approval, project: Project, approve: Bool) throws {
        let scope = Self.scope(id, project, draft: true)
        guard legacy || request == scope, review == proposal(change),
            let expiration = change.expiration, expiration > Date() else {
            throw BridgeError.invalid
        }
        // This explicit decision also binds a review restored from a legacy ID.
        request = scope
        let progress = "Saved and verified " + change.destination
        save = approve ? Self.digest(id, progress, progress + "\n\n" + change.content) : nil
    }

    enum Source { case lookup, submission, approval, decline, cancellation }

    mutating func verify(_ job: Job, project: Project, source: Source) throws {
        guard job.id == id, project.id == job.projectId, job.progress.hasText else { throw BridgeError.invalid }
        let draft = request == Self.scope(id, project, draft: true)
        guard legacy || draft || request == Self.scope(id, project, draft: false) else {
            throw BridgeError.invalid
        }
        switch source {
        case .approval:
            guard job.status == .completed || job.status == .failed else { throw BridgeError.invalid }
        case .decline:
            guard job.status == .cancelled else { throw BridgeError.invalid }
        case .cancellation:
            // The task can finish just before the cancellation reaches the Mac.
            guard !job.status.pending else { throw BridgeError.invalid }
        case .lookup, .submission: break
        }

        switch job.status {
        case .queued, .running, .cancelled:
            guard job.answer == nil, job.approval == nil, job.error == nil,
                review == nil || job.status == .cancelled else { throw BridgeError.invalid }
        case .failed:
            guard job.answer == nil, job.approval == nil, job.error == job.progress else { throw BridgeError.invalid }
        case .completed:
            guard job.error == nil, job.approval == nil, let answer = job.answer, answer.hasText else {
                throw BridgeError.invalid
            }
            if draft || save != nil {
                guard save == Self.digest(id, job.progress, answer) else { throw BridgeError.invalid }
            } else if request != nil && answer.utf16.count > 64_000 {
                throw BridgeError.invalid
            }
        case .review:
            guard draft || legacy, job.answer == nil, job.error == nil,
                let change = job.approval, UUID(uuidString: change.id) != nil,
                change.content.hasText, change.content.utf16.count <= 64_000,
                // A bridge started before the upgrade can still have a pending draft.
                // The receipt below binds the exact name, including its original prefix.
                change.destination == project.name + "/CodexDisplay-" + id + ".md"
                    || change.destination == project.name + "/CodexVision-" + id + ".md",
                let expiration = change.expiration, expiration > Date()
            else { throw BridgeError.invalid }
            let identity = proposal(change)
            guard review == nil || review == identity else { throw BridgeError.invalid }
            review = identity
        }
    }
}

private extension String {
    var hasText: Bool { !trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}
