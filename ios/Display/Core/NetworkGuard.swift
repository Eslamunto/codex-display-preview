import CryptoKit
import Foundation
import Security

/// LAN and Tailscale use the exact certificate paired out of band, plus the
/// platform's hostname and expiry checks. Hosted services use normal TLS.
final class NetworkGuard: NSObject, URLSessionTaskDelegate {
    let endpoint: Endpoint
    init(endpoint: Endpoint) { self.endpoint = endpoint }

    func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 35
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard let expected = endpoint.pin else { return completionHandler(.performDefaultHandling, nil) }
        let protection = challenge.protectionSpace
        guard protection.authenticationMethod == NSURLAuthenticationMethodServerTrust,
            protection.host.lowercased() == endpoint.origin.host?.lowercased(),
            protection.port == (endpoint.origin.port ?? 443),
            let trust = protection.serverTrust,
            let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
            SHA256.hash(data: SecCertificateCopyData(leaf) as Data).map({ String(format: "%02x", $0) }).joined()
                == expected,
            SecTrustSetAnchorCertificates(trust, [leaf] as CFArray) == errSecSuccess,
            SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
            SecTrustEvaluateWithError(trust, nil)
        else { return completionHandler(.cancelAuthenticationChallenge, nil) }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

enum BridgeError: LocalizedError {
    case unauthorized, missing
    case rejected(String)
    case invalid
    var errorDescription: String? {
        switch self {
        case .unauthorized: return "Check your pairing code or pair again. Your Mac may have revoked this phone."
        case .missing: return "This task is no longer available on your Mac."
        case .rejected(let reason): return reason
        case .invalid: return "Unexpected reply. Verify the server address and version."
        }
    }
}

enum VoiceReplyError: Error { case changed, writerActive, unavailable, expired, failed, unverified }

final class MacBridge: Sendable {
    private let session: URLSession
    private let endpoint: Endpoint
    private let token: String?

    init(_ endpoint: Endpoint, token: String? = nil, session: URLSession? = nil) {
        self.endpoint = endpoint
        self.token = token
        self.session = session ?? NetworkGuard(endpoint: endpoint).session()
    }

    deinit { session.finishTasksAndInvalidate() }

    private struct Paired: Decodable { let token: String }
    private struct Listing: Decodable { let projects: [Project] }
    private struct Success: Decodable { let ok: Bool }
    private struct Fault: Decodable { let error: String }

    private func call<T: Decodable>(_ route: String, _ method: String = "GET", body: Data? = nil) async throws -> T {
        var request = URLRequest(url: endpoint.origin.appendingPathComponent("v1/" + route))
        request.httpMethod = method
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if route == "projects" { request.timeoutInterval = 5 }
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse, data.count < 2_000_000 else { throw BridgeError.invalid }
        switch response.statusCode {
        case 200..<300:
            // An accepted or partial response cannot verify a task or save.
            guard response.statusCode == 200 else { throw BridgeError.invalid }
            guard let decoded = try? JSONDecoder().decode(T.self, from: data) else { throw BridgeError.invalid }
            return decoded
        case 401, 403: throw BridgeError.unauthorized
        case 408, 500...599:
            // An intermediary timeout may have occurred after a successful
            // write. Preserve the ID and ask the bridge what happened.
            throw URLError(.badServerResponse)
        case 400...499:
            guard let fault = try? JSONDecoder().decode(Fault.self, from: data) else { throw BridgeError.invalid }
            if response.statusCode == 404 {
                // Only the original task lookup can retire a pending receipt.
                // A missing route or project listing says nothing about a save.
                if method == "GET", route.hasPrefix("tasks/"),
                    UUID(uuidString: String(route.dropFirst("tasks/".count))) != nil,
                    fault.error == "No task in this session." {
                    throw BridgeError.missing
                }
                if method == "POST", route == "tasks", fault.error == "Project unavailable." {
                    throw BridgeError.rejected(fault.error)
                }
                throw BridgeError.invalid
            }
            // Only a known rejection of this operation can retire a receipt.
            // Unknown faults may come from an intermediary after delivery.
            guard method == "POST" else { throw BridgeError.invalid }
            if route == "tasks" {
                switch (response.statusCode, fault.error) {
                case (400, "Expected a task UUID, allowed project, request and mode."),
                    (400, "Expected a JPEG or PNG frame."), (409, "This project is busy."),
                    (413, "Selected frame exceeds 5 MB."), (413, "Request too large."),
                    (429, "Too many tasks. Wait before starting another."):
                    throw BridgeError.rejected(fault.error)
                default: throw BridgeError.invalid
                }
            }
            if route.hasSuffix("/review"), response.statusCode == 409, fault.error == "Review is no longer valid." {
                throw BridgeError.rejected(fault.error)
            }
            throw BridgeError.invalid
        default: throw BridgeError.invalid
        }
    }
    func pair(_ code: String) async throws -> Credential {
        let p: Paired = try await call("pair", "POST", body: JSONEncoder().encode(["code": code]))
        guard !p.token.isEmpty else { throw BridgeError.invalid }
        return Credential(endpoint: endpoint, token: p.token, taskScope: UUID())
    }
    func revoke() async throws {
        let result: Success = try await call("pair", "DELETE")
        guard result.ok else { throw BridgeError.invalid }
    }
    func projects() async throws -> [Project] {
        let response: Listing = try await call("projects")
        let projects = response.projects
        guard !projects.isEmpty, Set(projects.map(\.id)).count == projects.count,
            projects.allSatisfy({
                !$0.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            })
        else { throw BridgeError.invalid }
        return projects
    }
    func create(_ request: RequestBody) async throws -> Job {
        try await call("tasks", "POST", body: JSONEncoder().encode(request))
    }
    func get(_ id: String) async throws -> Job { try await call("tasks/" + id) }
    func cancel(_ id: String) async throws -> Job {
        try await call("tasks/" + id + "/cancel", "POST", body: Data("{}".utf8))
    }
    func review(_ id: String, approval: String, approve: Bool) async throws -> Job {
        try await call(
            "tasks/" + id + "/review", "POST",
            body: JSONEncoder().encode(["approvalId": approval, "decision": approve ? "approve" : "deny"]))
    }
}

extension MacBridge {
    func pairThreads(_ code: String, replies: Bool = false) async throws -> Credential {
        let response: Paired = try await call(replies ? "replies/pair" : "threads/pair", "POST", body: JSONEncoder().encode(["code": code]))
        guard !response.token.isEmpty else { throw BridgeError.invalid }
        return Credential(endpoint: endpoint, token: response.token)
    }

    func revokeThreads(replies: Bool = false) async throws {
        let result: Success = try await call(replies ? "replies/pair" : "threads/pair", "DELETE")
        guard result.ok else { throw BridgeError.invalid }
    }

    func checkThreads() async throws {
        let result: Success = try await call("threads/check")
        guard result.ok else { throw BridgeError.invalid }
    }

    func threads() async throws -> [SavedThread] {
        struct History: Decodable { let threads: [SavedThread] }
        let result: History = try await call("threads")
        let rows = result.threads
        guard rows.count <= 50, Set(rows.map(\.id)).count == rows.count,
              rows.allSatisfy({ !$0.title.isEmpty && !$0.project.isEmpty && $0.title.count <= 120 }) else {
            throw BridgeError.invalid
        }
        return rows
    }

    func threadAnswer(_ id: UUID) async throws -> String? {
        try await threadDetail(id).answer
    }

    func threadDetail(_ id: UUID) async throws -> ThreadDetail {
        let result: ThreadDetail = try await call("threads/" + id.uuidString.lowercased())
        guard result.id == id, (result.answer?.count ?? 0) <= 4000 else { throw BridgeError.invalid }
        return result
    }

    func sendReply(_ id: UUID, _ ticket: UUID, _ text: String) async throws -> String {
        struct Receipt: Decodable {
            let id, ticket: UUID
            let status: String
            let answer, reason: String?
            let writerActive: Bool?
        }
        let key = ticket.uuidString.lowercased()
        let path = "threads/" + id.uuidString.lowercased() + "/replies"
        let data = try JSONEncoder().encode(["ticket": key, "text": text])
        let transient: Set<URLError.Code> = [.badServerResponse, .networkConnectionLost, .timedOut,
                                              .cannotConnectToHost, .notConnectedToInternet, .dnsLookupFailed]
        var retries = 3
        for attempt in 0...130 {
            try Task.checkCancellation()
            let result: Receipt
            do {
                // Never replay the POST, even when the Mac reports a consumed ticket.
                if attempt == 0 {
                    result = try await call(path, "POST", body: data)
                } else {
                    result = try await call(path + "/" + key)
                }
            } catch BridgeError.invalid where attempt == 0 {
                // A conflict or undecodable response cannot prove a send failed.
                continue
            } catch let error as URLError where transient.contains(error.code) {
                if attempt == 0 { continue }
                guard retries > 0 else { throw VoiceReplyError.unverified }
                retries -= 1
                try await Task.sleep(for: .milliseconds(350))
                continue
            } catch {
                try Task.checkCancellation()
                throw VoiceReplyError.unverified
            }
            guard result.id == id, result.ticket == ticket else { throw VoiceReplyError.unverified }
            if result.writerActive == true {
                guard result.status == "not_sent", result.reason == "changed", result.answer == nil else {
                    throw VoiceReplyError.unverified
                }
                throw VoiceReplyError.writerActive
            }
            switch result.status {
            case "completed" where result.reason == nil:
                guard let answer = result.answer, (1...4000).contains(answer.count) else {
                    throw VoiceReplyError.unverified
                }
                return answer
            case "running" where result.answer == nil && result.reason == nil:
                try await Task.sleep(for: .seconds(1))
            case "failed" where result.answer == nil && result.reason == nil:
                // The original Mac service cannot tell whether a turn was saved.
                throw VoiceReplyError.failed
            case "not_sent" where result.answer == nil:
                switch result.reason {
                case "changed": throw VoiceReplyError.changed
                case "unavailable": throw VoiceReplyError.unavailable
                case "expired": throw VoiceReplyError.expired
                default: throw VoiceReplyError.unverified
                }
            default: throw VoiceReplyError.unverified
            }
        }
        throw VoiceReplyError.unverified
    }
}
