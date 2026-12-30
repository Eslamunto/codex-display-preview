import Darwin
import Foundation
import Security

struct Project: Codable, Identifiable, Equatable {
    let id: String
    let name: String
}

struct Job: Codable, Identifiable, Equatable {
    struct Approval: Codable, Equatable {
        let id, destination, content, expiresAt: String
        var expiration: Date? {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return f.date(from: expiresAt) ?? ISO8601DateFormatter().date(from: expiresAt)
        }
    }
    enum Status: String, Codable {
        case queued, running, review, completed, cancelled, failed
        var pending: Bool { [.queued, .running, .review].contains(self) }
    }
    let id, projectId: String
    let status: Status
    let progress: String
    var answer, error: String?
    var approval: Approval?
}

struct RequestBody: Encodable {
    let id: String
    let projectId: String
    let text: String
    let mode: String
    let imageBase64: String?
}

struct ServiceError: LocalizedError {
    let detail: String
    var errorDescription: String? { detail }
    init(_ detail: String) { self.detail = detail }
}

struct Endpoint: Codable, Equatable {
    let origin: URL
    let pin: String?

    init(from decoder: Decoder) throws {
        // Credentials restored from Keychain must satisfy the current policy too.
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let url = try fields.decode(URL.self, forKey: .origin)
        try self.init(url.absoluteString, pin: fields.decodeIfPresent(String.self, forKey: .pin))
    }

    init(_ raw: String, pin: String? = nil) throws {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: value), let host = components.host,
            !host.isEmpty, components.user == nil, components.password == nil,
            components.path.isEmpty || components.path == "/", components.query == nil, components.fragment == nil,
            let url = components.url
        else { throw ServiceError("Enter the Mac’s HTTPS address without a path.") }
        var valid = components.scheme?.lowercased() == "https"
        #if targetEnvironment(simulator) || os(macOS)
            if ["localhost", "127.0.0.1"].contains(host), components.scheme == "http" { valid = true }
        #endif
        guard valid else { throw ServiceError("Use HTTPS for the private connection.") }
        // Only this range has an ATS exception for custom server trust.
        // inet_aton also recognizes abbreviated and nondecimal IPv4 literals.
        var address = in_addr()
        if pin == nil, inet_aton(host, &address) == 1 {
            let isShared = withUnsafeBytes(of: address.s_addr) { $0[0] == 100 && (64...127).contains($0[1]) }
            if isShared {
                throw ServiceError("Use the full Tailscale address and fingerprint shown on your Mac.")
            }
        }
        if let pin {
            guard pin.utf8.count == 64, pin.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else {
                throw ServiceError("Invalid pairing fingerprint.")
            }
        }
        self.origin = url
        self.pin = pin
    }
}

struct PairDetails: Equatable {
    let endpoint: Endpoint
    let code: String
    static func destination(_ raw: String) throws -> Endpoint {
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(
            separator: "#", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { throw ServiceError("Check the Mac address.") }
        return try Endpoint(String(parts[0]), pin: parts.count == 2 ? String(parts[1]) : nil)
    }

    static func destinationError(_ raw: String) -> String? {
        do { _ = try destination(raw); return nil }
        catch { return error.localizedDescription }
    }

    init(_ raw: String, code: String) throws {
        endpoint = try Self.destination(raw)
        guard code.utf8.count == 8, code.utf8.allSatisfy({ (48...57).contains($0) }) else {
            throw ServiceError("Enter the 8 digits shown on your Mac.")
        }
        self.code = code
    }
}

struct Credential: Codable, Equatable {
    let endpoint: Endpoint
    let token: String
    // Local to Keychain. Older Mac pairings and independent Live credentials have no scope.
    let taskScope: UUID?
    // Older Live items stored this choice separately in preferences.
    let liveViaMac: Bool?

    init(endpoint: Endpoint, token: String, taskScope: UUID? = nil, liveViaMac: Bool? = nil) {
        self.endpoint = endpoint
        self.token = token
        self.taskScope = taskScope
        self.liveViaMac = liveViaMac
    }

    func usesLiveGateway(legacyProxy: Bool) -> Bool {
        // Only a paired Mac can supply a pinned endpoint. For older unpinned
        // connections the original preference is the only available signal.
        endpoint.pin != nil || (liveViaMac ?? legacyProxy)
    }

    func liveBroker(pairedWith mac: Credential?, legacyProxy: Bool) throws -> URL {
        guard taskScope == nil, token != mac?.token else {
            throw ServiceError("Use a separate Live device token. Your Mac project token cannot start calls.")
        }
        guard usesLiveGateway(legacyProxy: legacyProxy) else { return endpoint.origin }
        guard mac?.endpoint == endpoint else { throw ServiceError("Reconnect Live in Settings for this Mac.") }
        return endpoint.origin.appendingPathComponent("live")
    }
}

enum Vault {
    private static func query(_ id: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            // Persisted Keychain namespace. Changing it would hide existing Mac and Live pairings.
            kSecAttrService as String: "CodexVision.credentials",
            kSecAttrAccount as String: id,
        ]
    }

    static func load(_ id: String) -> Credential? {
        var attrs = query(id)
        attrs[kSecReturnData as String] = true
        attrs[kSecMatchLimit as String] = kSecMatchLimitOne
        var data: CFTypeRef?
        guard SecItemCopyMatching(attrs as CFDictionary, &data) == errSecSuccess,
            let data = data as? Data
        else { return nil }
        return try? JSONDecoder().decode(Credential.self, from: data)
    }

    static func save(_ item: Credential?, as id: String) throws {
        let base = query(id)
        guard let item else {
            let status = SecItemDelete(base as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw ServiceError("Unable to remove this pairing from Keychain.")
            }
            return
        }
        let attrs: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(item),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let status = SecItemUpdate(base as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            guard SecItemAdd(base.merging(attrs) { _, new in new } as CFDictionary, nil) == errSecSuccess
            else { throw ServiceError("Keychain could not save the connection.") }
        } else if status != errSecSuccess {
            throw ServiceError("Keychain could not update the connection.")
        }
    }
}
