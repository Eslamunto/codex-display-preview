import Foundation

enum LiveError: LocalizedError {
    case configuration, busy, authorization, gatewayDisabled, rateLimit, provider, network, protocolFailure, expired
    case checkUnavailable, brokerUnavailable, counterUnavailable, providerLimit, providerUnreachable

    var errorDescription: String? {
        switch self {
        case .configuration: return "Check your Live server URL and device token in Settings."
        case .checkUnavailable: return "This server does not support a device token check yet. No call was started."
        case .busy: return "A session is already running or finishing. Try again shortly."
        case .authorization: return "The Live server rejected the device token. Check your pairing."
        case .gatewayDisabled:
            return "Live is off on your Mac. Type quit in Terminal, open Start Live on Wi-Fi "
                + "or Start Live with Tailscale, then pair again."
        case .brokerUnavailable: return "Check the Live service on your Mac. Keep the Live launcher open and try again."
        case .counterUnavailable: return "The Live service could not update its daily counter. Check its storage before retrying."
        case .rateLimit: return "Wait at least five seconds between Live starts. If this continues, check the daily start limit."
        case .providerLimit: return "OpenAI limited the request. Check your API quota and usage before retrying."
        case .providerUnreachable: return "The Live service couldn’t reach OpenAI. Check its internet connection."
        case .provider: return "Live is unavailable. Check the server’s OpenAI project access or use a snapshot."
        case .network: return "Live connection lost. Check your network and try again."
        case .protocolFailure: return "Could not establish a live session. Start a new call to retry."
        case .expired: return "The five-minute limit ended this call. Start another when ready."
        }
    }
}

struct LiveOffer {
    private struct Request: Encodable { let sdp: String }
    private struct Answer: Decodable { let sdp: String }
    private struct Failure: Decodable { let error: String }

    private let url: URL
    private let credential: String

    init(broker: URL, token: String) throws {
        var valid = broker.scheme == "https"
        #if targetEnvironment(simulator)
            valid = valid || (broker.scheme == "http" && broker.host == "127.0.0.1")
        #endif
        guard valid, let host = broker.host, !host.isEmpty, broker.user == nil, broker.password == nil,
            broker.query == nil, broker.fragment == nil,
            token.range(of: "^[A-Za-z0-9_-]{32,256}$", options: .regularExpression) != nil,
            !token.hasPrefix("sk-"), !token.contains(where: { $0.isWhitespace })
        else { throw LiveError.configuration }
        url = broker.appendingPathComponent("v1/session")
        credential = token
    }

    func exchange(sdp: String, session: URLSession) async throws -> String {
        let body = try JSONEncoder().encode(Request(sdp: sdp))
        let response = try await post(body, session: session, token: credential)
        let data = try validate(response, expectedStatus: 201)
        guard data.count < 131_072,
            let answer = try? JSONDecoder().decode(Answer.self, from: data),
            answer.sdp.hasPrefix("v=0")
        else { throw LiveError.protocolFailure }
        return answer.sdp
    }

    /// Contains no SDP and cannot reserve a call or ask the provider for a session.
    func checkAuthorization(session: URLSession, allowLegacyMac: Bool = false) async throws {
        let body = try JSONEncoder().encode(["check": "authorization"])
        let response = try await post(body, session: session, token: credential)
        // Only the caller with a pinned, paired Mac may enable this. The previous
        // broker authenticated before parsing the control as an invalid offer.
        // Confirm that it rejects a fresh, format-valid synthetic credential.
        if allowLegacyMac, url.scheme == "https", url.path(percentEncoded: true) == "/live/v1/session",
            response.http.url == url, response.http.statusCode == 400,
            response.data == Data(#"{"error":"invalid_offer"}"#.utf8)
        {
            var control = UUID().uuidString
            while control == credential { control = UUID().uuidString }
            let denied = try await post(body, session: session, token: control)
            guard denied.http.url == url, denied.http.statusCode == 401,
                denied.data == Data(#"{"error":"unauthorized"}"#.utf8)
            else { throw LiveError.checkUnavailable }
            return
        }
        let data = try validate(response, expectedStatus: 200)
        guard data.count <= 1024,
            let result = try? JSONDecoder().decode([String: Bool].self, from: data),
            result == ["authorized": true]
        else { throw LiveError.protocolFailure }
    }

    private typealias Reply = (data: Data, http: HTTPURLResponse)

    private func post(_ body: Data, session: URLSession, token: String) async throws -> Reply {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.httpBody = body
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw LiveError.network }
        return (data, http)
    }

    private func validate(_ reply: Reply, expectedStatus: Int) throws -> Data {
        let (data, http) = reply
        if http.statusCode == expectedStatus { return data }
        let code = data.count <= 1024 ? (try? JSONDecoder().decode(Failure.self, from: data))?.error : nil
        switch http.statusCode {
        case 400 where expectedStatus == 200: throw LiveError.checkUnavailable
        case 401, 403: throw LiveError.authorization
        case 429 where code == "live_limit": throw LiveError.providerLimit
        case 429: throw LiveError.rateLimit
        case 502, 503:
            if url.path == "/live/v1/session" {
                if http.statusCode == 503, code == "live_gateway_disabled" { throw LiveError.gatewayDisabled }
                if expectedStatus == 200 || code == "broker_unavailable" || code == "invalid_broker_response"
                    || code == "response_too_large" { throw LiveError.brokerUnavailable }
            }
            if code == "quota_unavailable" { throw LiveError.counterUnavailable }
            if code == "live_unreachable" { throw LiveError.providerUnreachable }
            throw LiveError.provider
        default: throw LiveError.protocolFailure
        }
    }

    final class RejectRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}

/// The Live protocol has no turn-complete signal. Use the audio timeline to
/// group each speaker's captions independently, retaining only a short window.
struct LiveCaptions {
    struct Part {
        let text: String
        let start: Double
        let end: Double
    }
    private var parts: [Part] = []

    mutating func append(_ event: LiveEvent) -> String? {
        guard let delta = event.delta, !delta.isEmpty,
            let start = event.start_ms, let end = event.end_ms, end >= start
        else { return nil }
        let part = Part(text: delta, start: start, end: end)
        let index = parts.firstIndex(where: { $0.start > start }) ?? parts.endIndex
        parts.insert(part, at: index)
        if parts.count > 256 { parts.removeFirst(parts.count - 256) }
        return caption(until: nil)
    }

    func caption(until offset: Double?) -> String {
        let recent = parts.filter { $0.start <= (offset ?? .infinity) }
        guard let last = recent.last else { return "" }
        var start = last.start
        var words = [last.text]
        for part in recent.dropLast().reversed() {
            guard start - part.end < 1_750 else { break }
            start = part.start
            words.append(part.text)
        }
        return String(words.reversed().joined().suffix(1800))
    }
}

struct LiveEvent: Decodable {
    struct Delegation: Decodable {
        let id: String
        let target: String
    }
    struct Usage: Decodable {
        let seconds: Double?
    }
    let type: String
    let client_event_id: String?
    let delta: String?
    let start_ms: Double?
    let end_ms: Double?
    let offset_ms: Double?
    let delegation: Delegation?
    let usage: Usage?
    let reason: String?
}

enum LiveCommand {
    static func message(
        type: String, text: String? = nil, delegation: String? = nil,
        eventID: String = UUID().uuidString
    ) -> Data? {
        var payload: [String: Any] = ["type": type, "event_id": eventID]
        if let text {
            // Keep arbitrary, multilingual results safely below the 500-token append cap.
            payload["content"] = String(decoding: text.utf8.prefix(420), as: UTF8.self)
            payload["delegation_id"] = delegation ?? NSNull() as Any
        }
        return try? JSONSerialization.data(withJSONObject: payload)
    }
}
