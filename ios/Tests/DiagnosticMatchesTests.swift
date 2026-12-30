import XCTest

final class DiagnosticMatchesTests: XCTestCase {
    private func bytes(_ values: String...) -> Set<Data> { Set(values.map { Data($0.utf8) }) }

    func testOnlyWholeTokensAreIsolated() {
        let log = """
            version=1.23 time=09:1:50 task=prefix-u7/next
            request=unit-1a.23[4] other=opaque:[a-z].*
            deviceId: u7-extra tag=éu7
            """
        let candidates = bytes("1", "u7", "unit-1a", "unit-1a.23[4]", "opaque:[a-z].*")
        let result = DiagnosticMatches.scan(text: log, candidates: candidates)
        XCTAssertEqual(result.isolated, bytes("unit-1a.23[4]", "opaque:[a-z].*"))
        XCTAssertTrue(result.fields.isEmpty)
    }

    func testRepeatedValuesAndMixedEvidenceAreDistinctAndLiteral() {
        let log = #"""
            other=u7-extra deviceId: u7
            {"Device_Identifier":"u7","task":"u9"}
            "deviceId":"unit-1a.23[4]"
            DEVICE ID = Optional(DeviceIdentifier(rawValue: "a b,c"))
            """#
        let candidates = bytes("u7", "U7", "u9", "unit-1a.23[4]", "a b,c", "unit-1a")
        let result = DiagnosticMatches.scan(text: log, candidates: candidates)
        XCTAssertEqual(result.fields, bytes("u7", "unit-1a.23[4]", "a b,c"))
        XCTAssertEqual(result.isolated, result.fields.union(bytes("u9")))
    }

    func testCanonicalEquivalenceAndEscapesAreNotByteEquality() {
        let log = "deviceId: \"e\u{301}\"\ndeviceId: \"u\\u0037\""
        let result = DiagnosticMatches.scan(text: log, candidates: bytes("é", "e\u{301}", "u7"))
        XCTAssertEqual(result.fields, bytes("e\u{301}"))
        XCTAssertEqual(result.isolated, result.fields)
    }

    func testQuotedMessagesAndLookalikeKeysAreNotDeviceFields() {
        let log = #"""
            msg="deviceId: u7"
            {"note":"sample \"deviceId\": \"u7\""}
            {"deviceId":"u\u0037"}
            other-deviceId: u7
            request.deviceId=u7
            deviceId: nil taskID=u7
            deviceId: <redacted>
            """#
        let result = DiagnosticMatches.scan(text: log, candidates: bytes("u7", "nil", "redacted"))
        XCTAssertTrue(result.fields.isEmpty)
        XCTAssertTrue(result.isolated.contains(Data("u7".utf8)))
    }

    func testQuotedPrefixesAndUnbalancedValuesStayInconclusive() {
        let log = #"""
            deviceId="u7 extra"
            deviceId='u7,more'
            deviceId="u7"-extra
            deviceId="u7
            deviceId: Optional("u7"
            deviceId: <u7]
            deviceId:
            u7-extra
            """#
        let result = DiagnosticMatches.scan(text: log, candidates: bytes("u7"))
        XCTAssertTrue(result.fields.isEmpty)
        XCTAssertTrue(result.isolated.isEmpty)
    }

    func testUUIDOffsetsUseUTF16AcrossWrappersAndQuotedKeys() {
        let id = UUID().uuidString
        let rows = ["🛠️ deviceId: <\(id)>", "\"device_id\":\"\(id)\"", "Device Identifier = [\(id)]",
                    "deviceId: Optional(DeviceIdentifier(rawValue:          \"\(id)\"))", "deviceId: UUID(\(id))"]
        var log = ""
        var offsets = Set<Int>()
        for row in rows {
            offsets.insert(log.utf16.count + (row as NSString).range(of: id).location)
            log += row + "\r\n"
        }
        log += "deviceId: nil task=\(id)\nmsg=\"deviceId: \(id)\"\ndeviceId: \(id)-extra"
        XCTAssertEqual(DiagnosticMatches.scan(text: log, candidates: []).uuidFields, offsets)
    }
}
