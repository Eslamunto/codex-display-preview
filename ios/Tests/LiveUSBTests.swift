import Security
import XCTest
@testable import CodexDisplay

final class LiveUSBTests: XCTestCase {
    private let prefix = "codexdisplay://live-usb?request="
    private let origin = "https://100.64.1.2:8787"
    private let pin = String(repeating: "a", count: 64)
    private let request = UUID().uuidString.lowercased()

    private func directory() throws -> URL {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func prepare(_ root: URL, scheme: String = "codexdisplay") throws -> LiveUSB {
        let url = try XCTUnwrap(URL(string: scheme + "://live-usb?request=" + request))
        let start = root.appendingPathComponent("cv-live-" + request + ".start")
        let header = ["request": request, "address": origin + "#" + pin]
        try JSONEncoder().encode(header).write(to: start)
        return try XCTUnwrap(LiveUSB(url, root: root))
    }

    func testPriorUSBLinkRequiresAndConsumesTheSameStartFile() throws {
        let root = try directory()
        let setup = try prepare(root, scheme: "codexvision")
        XCTAssertTrue(setup.matches(try Endpoint(origin, pin: pin)))
        XCTAssertNil(LiveUSB(try XCTUnwrap(URL(string: prefix + request)), root: root))
    }

    func testLinkAloneCannotStartUSBEnrollmentOrChangePairing() throws {
        let root = try directory()
        for suffix in [request, request + "&token=no", request + "#extra", "../elsewhere", ""] {
            XCTAssertNil(LiveUSB(try XCTUnwrap(URL(string: prefix + suffix)), root: root))
        }
        let setup = try prepare(root)
        XCTAssertFalse(setup.matches(try Endpoint(origin, pin: String(repeating: "b", count: 64))))
        XCTAssertFalse(setup.matches(try Endpoint("https://100.64.1.3:8787", pin: pin)))
        XCTAssertFalse(setup.matches(nil))
        XCTAssertNil(LiveUSB(try XCTUnwrap(URL(string: prefix + request)), root: root), "Start is single use")
        setup.finish(false)
    }

    @MainActor
    func testAcceptedTokenDoesNotResolveProviderOrStartFailures() {
        let studio = Studio()
        for viaUSB in [true, false] {
            for error in [LiveError.provider, .providerLimit, .providerUnreachable, .rateLimit, .counterUnavailable] {
                studio.live.onError?(error.localizedDescription)
                XCTAssertEqual(studio.alert, error.localizedDescription)
                studio.liveTokenAccepted(viaUSB: viaUSB)
                XCTAssertTrue(studio.liveTokenChecked)
                XCTAssertEqual(studio.alert, error.localizedDescription)
            }
        }
    }

    #if DEBUG
    @MainActor
    private func rejectUnpairedUSBRequest(_ studio: Studio) async throws {
        let url = try XCTUnwrap(URL(string: prefix + request))
        let base = URL.cachesDirectory.appendingPathComponent("cv-live-" + request)
        let start = base.appendingPathExtension("start")
        let result = base.appendingPathExtension("result")
        defer {
            try? FileManager.default.removeItem(at: start)
            try? FileManager.default.removeItem(at: result)
        }
        try JSONEncoder().encode(["request": request, "address": origin + "#" + pin]).write(to: start)
        await studio.open(url)
        XCTAssertTrue(studio.alert?.contains("pair this Mac") == true)
    }

    @MainActor
    func testUSBRetryClearsOnlyTheEarlierSetupWarning() async throws {
        let prefs = try FixturePreferences()
        defer { prefs.close() }
        let studio = Studio(desk: TaskDesk(testCredential: nil, session: .shared, preferences: prefs.defaults))
        try await rejectUnpairedUSBRequest(studio)
        studio.liveTokenAccepted(viaUSB: false)
        XCTAssertNotNil(studio.alert)
        studio.liveTokenAccepted(viaUSB: true)
        XCTAssertNil(studio.alert)
    }

    @MainActor
    func testUSBRetryDoesNotLoseOrResurrectAnEarlierLimit() async throws {
        let prefs = try FixturePreferences()
        defer { prefs.close() }
        let studio = Studio(desk: TaskDesk(testCredential: nil, session: .shared, preferences: prefs.defaults))
        let limit = LiveError.providerLimit.localizedDescription
        studio.live.onError?(limit)
        try await rejectUnpairedUSBRequest(studio)
        try await rejectUnpairedUSBRequest(studio)
        studio.liveTokenAccepted(viaUSB: true)
        XCTAssertEqual(studio.alert, limit)
        try await rejectUnpairedUSBRequest(studio)
        studio.alert = nil
        studio.liveTokenAccepted(viaUSB: true)
        XCTAssertNil(studio.alert)
    }
    #endif

    @MainActor
    func testAcceptedTokenClearsRejectionButPreservesUnrelatedAlert() {
        let studio = Studio()
        for viaUSB in [true, false] {
            studio.live.onError?(LiveError.authorization.localizedDescription)
            studio.liveTokenAccepted(viaUSB: viaUSB)
            XCTAssertNil(studio.alert)
            studio.live.onError?(LiveError.authorization.localizedDescription)
            studio.alert = "Camera interrupted"
            studio.liveTokenAccepted(viaUSB: viaUSB)
            XCTAssertEqual(studio.alert, "Camera interrupted")
        }
    }

    func testEncryptedUSBTransferCleansUpAndReturnsOnlyStatus() async throws {
        let root = try directory()
        let base = root.appendingPathComponent("cv-live-" + request)
        let setup = try prepare(root)
        XCTAssertTrue(setup.matches(try Endpoint(origin, pin: pin)))
        let receive = Task { try await setup.receive() }
        defer { receive.cancel() }
        let keyFile = base.appendingPathExtension("pub")
        for _ in 0..<150 {
            if FileManager.default.fileExists(atPath: keyFile.path) { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        let publicKey = try XCTUnwrap(SecKeyCreateWithData(try Data(contentsOf: keyFile) as CFData,
                                                         attributes as CFDictionary, nil))
        let input = String(repeating: "fixture_", count: 8)
        let sealed = try XCTUnwrap(SecKeyCreateEncryptedData(publicKey, .rsaEncryptionOAEPSHA256,
                                                            Data(input.utf8) as CFData, nil))
        try (sealed as Data).write(to: base.appendingPathExtension("sealed"), options: .atomic)
        let received = try await receive.value
        XCTAssertTrue(received == input)
        setup.finish(true)
        let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertEqual(files, [base.lastPathComponent + ".result"])
        XCTAssertEqual(try String(contentsOf: base.appendingPathExtension("result"), encoding: .utf8), "saved")
    }
}
