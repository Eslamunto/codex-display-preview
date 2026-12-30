import Foundation
import Security

/// A URL can wake the app but cannot enroll it. A connected development Mac
/// must also deliver a fresh, matching request inside this app's container.
struct LiveUSB: Sendable {
    private struct Request: Decodable {
        let request, address: String
    }
    private let base: URL
    private let address: String

    init?(_ url: URL, root: URL = .cachesDirectory) {
        guard let scheme = AppLink.scheme(url) else { return nil }
        let prefix = scheme + "://live-usb?request="
        let raw = url.absoluteString
        guard raw.hasPrefix(prefix), raw.utf8.count == prefix.utf8.count + 36 else { return nil }
        let id = String(raw.dropFirst(prefix.count))
        guard UUID(uuidString: id)?.uuidString.lowercased() == id else { return nil }
        let base = root.appendingPathComponent("cv-live-" + id)
        let start = base.appendingPathExtension("start")
        guard let info = try? start.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]),
            info.isRegularFile == true, let size = info.fileSize, size <= 512,
            let modified = info.contentModificationDate, abs(modified.timeIntervalSinceNow) < 90,
            let data = try? Data(contentsOf: start), let header = try? JSONDecoder().decode(Request.self, from: data),
            header.request == id
        else { return nil }
        do { try FileManager.default.removeItem(at: start) } catch { return nil }
        self.base = base
        address = header.address
    }

    func matches(_ endpoint: Endpoint?) -> Bool {
        guard let endpoint, let pin = endpoint.pin, let host = endpoint.origin.host,
            host.wholeMatch(of: #/100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d{1,3}\.\d{1,3}/#) != nil
        else { return false }
        return address == "https://" + host + ":8787#" + pin
            && endpoint.origin.absoluteString == "https://" + host + ":8787"
    }

    /// Only the one-use public key and encrypted response cross the USB
    /// file channel. The private key lives for this transfer only.
    func receive() async throws -> String {
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 3072, kSecAttrIsPermanent: false,
        ]
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, nil),
            let pub = SecKeyCopyPublicKey(key), let der = SecKeyCopyExternalRepresentation(pub, nil)
        else { throw LiveError.configuration }
        try Task.checkCancellation()
        try (der as Data).write(to: base.appendingPathExtension("pub"), options: [.atomic, .completeFileProtection])
        let sealed = base.appendingPathExtension("sealed")
        let deadline = ContinuousClock.now + .seconds(45)
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(200))
            guard let info = try? sealed.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                info.isRegularFile == true, info.fileSize == SecKeyGetBlockSize(key)
            else { continue }
            let bytes = try Data(contentsOf: sealed)
            guard let opened = SecKeyCreateDecryptedData(key, .rsaEncryptionOAEPSHA256, bytes as CFData, nil),
                let token = String(data: opened as Data, encoding: .utf8)
            else { throw LiveError.configuration }
            return token
        }
        throw LiveError.network
    }

    func finish(_ saved: Bool) {
        for suffix in ["pub", "sealed"] { try? FileManager.default.removeItem(at: base.appendingPathExtension(suffix)) }
        let status = base.appendingPathExtension("result")
        try? Data((saved ? "saved" : "rejected").utf8).write(to: status, options: [.atomic, .completeFileProtection])
        Task {
            try? await Task.sleep(for: .seconds(60))
            try? FileManager.default.removeItem(at: status)
        }
    }
}
