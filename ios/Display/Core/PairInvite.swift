import Foundation

// Accept links from existing Mac listeners during the app upgrade. Each route
// still verifies the exact prefix and the entire payload independently.
enum AppLink {
    static func scheme(_ url: URL) -> String? {
        guard let scheme = url.scheme, scheme == "codexdisplay" || scheme == "codexvision" else { return nil }
        return scheme
    }
}

/// A QR invitation only fills in the address. Pairing still requires a separate
/// code and an explicit action on the iPhone.
struct PairInvite {
    let address: String

    init?(_ url: URL, threads: Bool = false, replies: Bool = false) {
        let raw = url.absoluteString
        guard let scheme = AppLink.scheme(url) else { return nil }
        let route = replies ? "replies" : threads ? "threads" : "pair"
        let prefix = scheme + "://" + route + "?address="
        guard raw.utf8.count <= 160, raw.hasPrefix(prefix), !raw.contains("#"),
            let address = raw.dropFirst(prefix.count).removingPercentEncoding,
            let match = address.wholeMatch(
                of: #/https://([0-9]{1,3}(?:\.[0-9]{1,3}){3}):([1-9][0-9]{3,4})#[0-9a-f]{64}/#),
            let port = UInt16(match.2), port >= 1024
        else { return nil }

        // Require canonical decimal octets, excluding abbreviated, octal,
        // hexadecimal and out-of-range forms before any URL normalization.
        let octets = match.1.split(separator: ".").compactMap { UInt8($0) }
        guard octets.count == 4, octets.map(String.init).joined(separator: ".") == match.1,
            octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1]))
                || (octets[0] == 192 && octets[1] == 168)
                || (octets[0] == 100 && (64...127).contains(octets[1]))
        else { return nil }
        self.address = address
    }
}

/// A fresh scan, including the same QR after a code rotation, invalidates
/// everything entered for the prior invitation. Keep this state in memory.
struct PairingForm {
    private(set) var revision = UUID()
    var warning: String?
    var address = "" {
        didSet {
            guard address != oldValue else { return }
            warning = nil
            code = ""
            revision = UUID()
        }
    }

    // SwiftUI can write an unchanged value again on focus loss when the
    // Pair button disables the SecureField. Only a real edit invalidates a tap.
    var code = "" { didSet { if oldValue != code { revision = UUID() } } }

    var fingerprint: String? {
        guard let pin = try? PairDetails.destination(address).pin else { return nil }
        return String(pin.suffix(10))
    }

    var ready: Bool { (try? PairDetails(address, code: code)) != nil }
}
