import XCTest

@testable import CodexDisplay

final class PairInviteTests: XCTestCase {
    private let pin = String(repeating: "0123456789abcdef", count: 4)
    private let prefix = "codexdisplay://pair?address="

    private func encoded(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: ".")))!
    }

    func testEarlierMacInvitesStillRequireTheExactRouteAndAddress() throws {
        let address = "https://100.64.0.1:8788#" + pin
        for route in ["pair", "threads", "replies"] {
            let raw = "codexvision://" + route + "?address=" + encoded(address)
            let invite = PairInvite(try XCTUnwrap(URL(string: raw)), threads: route == "threads", replies: route == "replies")
            XCTAssertEqual(invite?.address, address)
            XCTAssertNil(PairInvite(try XCTUnwrap(URL(string: raw)), threads: route != "threads"))
            XCTAssertNil(PairInvite(try XCTUnwrap(URL(string: raw + "&extra")), threads: route == "threads", replies: route == "replies"))
        }
    }

    func testValidLANInvitesOnlyPrefillThePinnedAddress() throws {
        for host in ["10.0.0.1:1024", "172.16.0.5:8787", "172.31.255.1:4433", "192.168.123.123:65535"] {
            let expected = "https://" + host + "#" + pin
            let url = try XCTUnwrap(URL(string: prefix + encoded(expected)))
            let invite = try XCTUnwrap(PairInvite(url))
            XCTAssertEqual(invite.address, expected)
            XCTAssertThrowsError(try PairDetails(invite.address, code: ""))
            let details = try PairDetails(invite.address, code: "12345678")
            XCTAssertEqual(details.endpoint.origin.absoluteString, "https://" + host)
            XCTAssertEqual(details.endpoint.pin, pin)
        }
    }

    func testTailnetInviteStillNeedsAPinAndSeparatePairingCode() throws {
        for ip in ["100.64.0.1", "100.82.104.20", "100.127.255.254"] {
            let base = "https://" + ip + ":8787"
            XCTAssertNil(PairInvite(try XCTUnwrap(URL(string: prefix + encoded(base)))))
            let address = base + "#" + pin
            let invite = try XCTUnwrap(PairInvite(try XCTUnwrap(URL(string: prefix + encoded(address)))))
            XCTAssertEqual(invite.address, address)
            XCTAssertThrowsError(try PairDetails(invite.address, code: ""))
        }
    }

    func testTailscaleRequiresPinnedHTTPSIncludingRestoredCredentials() throws {
        for ip in ["100.64.0.0", "100.82.104.20", "100.127.255.255", "0x64400001", "100.64.1"] {
            let base = "https://" + ip + ":8787"
            XCTAssertThrowsError(try PairDetails(base, code: "12345678"))
            XCTAssertThrowsError(try Endpoint("http://" + ip, pin: pin))
            XCTAssertThrowsError(try Endpoint(base, pin: pin + "\n"))
            let stored = try JSONEncoder().encode(["origin": base])
            XCTAssertThrowsError(try JSONDecoder().decode(Endpoint.self, from: stored))
            let endpoint = try Endpoint(base, pin: pin)
            let encoded = try JSONEncoder().encode(endpoint)
            XCTAssertEqual(try JSONDecoder().decode(Endpoint.self, from: encoded), endpoint)
        }
        for ip in ["100.63.255.255", "100.128.0.0", "host.example.org"] {
            XCTAssertNil(try Endpoint("https://" + ip).pin)
        }
    }

    func testRejectsInvalidHostsPortsPinsAndEmbeddedData() throws {
        let base = "https://192.168.0.4:8787"
        let values =
            [
                "127.0.0.1", "0.0.0.0", "169.254.1.1", "100.63.255.255", "100.128.0.0", "172.15.1.1", "172.32.1.1",
                "192.167.1.1", "192.169.1.1", "10.256.0.1", "010.0.0.1", "10.0.0.01", "10.1",
                "0x0a000001", "10.0.0.1.example.org", "localhost", "[::1]", "user@10.0.0.1",
            ].map { "https://" + $0 + ":8787#" + pin } + [
                "http://10.0.0.1:8787#" + pin, "https://10.0.0.1#" + pin, "https://10.0.0.1:0#" + pin,
                "https://10.0.0.1:1023#" + pin, "https://10.0.0.1:08787#" + pin, "https://10.0.0.1:65536#" + pin,
                base + "/#" + pin, base + "?x=1#" + pin, base, base + "#", base + "#" + pin.uppercased(),
                base + "#" + pin + "0", base + "#" + pin.dropLast(), base + "#" + pin + "\n",
                base + "#" + pin + "\0", base + "#" + pin + "&code=12345678", base + "%23" + pin,
            ]
        for value in values {
            let url = try XCTUnwrap(URL(string: prefix + encoded(value)))
            XCTAssertNil(PairInvite(url), value)
        }
    }

    func testRejectsExtraFieldsAndAlternateRoutes() throws {
        let value = encoded("https://10.0.0.1:8787#" + pin)
        let valid = prefix + value
        for input in [
            valid + "&address=" + value, valid + "&x", valid + "&code=12345678", valid + "&token=test",
            valid + "&", valid + "#", valid + "#outside", "codexdisplay://pair?address=https://10.0.0.1:8787#" + pin,
            "codexdisplay://pair/?address=" + value, "codexdisplay://user@pair?address=" + value,
            "codexdisplay://pair:443?address=" + value, "codexdisplay://pair?code=12345678&address=" + value,
            "codexdisplay://pair?metaWearablesAction=" + value, "https://pair?address=" + value,
        ] {
            let url = try XCTUnwrap(URL(string: input))
            XCTAssertNil(PairInvite(url), input)
        }
    }
}
