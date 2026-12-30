import XCTest
#if DEBUG && !targetEnvironment(simulator)
    import MWDATCore
#endif
@testable import CodexDisplay

/// Test bundle only. Do not return log contents, paths, errors or identifiers to XCTest.
private struct DiagnosticCounts: Equatable {
    var files = 0
    var nearby = 0
    var distinct = 0
    var direct = 0
    var known = 0
    var matched = 0
    var missing = 0
    var elsewhere = 0
    var devices = 0
    var opaqueHits = 0
    var opaqueIsolated = 0
    var opaqueFields = 0

    static func read(in caches: URL, devices: [String] = []) -> Self? {
        guard let snapshot = DiagnosticSnapshot.read(in: caches) else { return nil }
        return scan(snapshot, devices: devices)
    }

    static func scan(_ snapshot: DiagnosticSnapshot, devices: [String]) -> Self? {
        do {
            // Keep the initial proximity scan reproducible, but never interpret a
            // nearby task ID as the direct value of a redacted or nil device field.
            let field = #"\bdevice[_ ]?(?:id|identifier)["']?[ \t]*[:=][ \t]*"#
            let uuid = #"([a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12})"#
            let nearby = try NSRegularExpression(pattern: field + #"[^\r\n,;]{0,39}?"# + uuid, options: .caseInsensitive)
            // Retain the original proximity measure, but require a complete
            // token for a comparison with DAT. Never return either set.
            let token = try NSRegularExpression(pattern: #"(?<![\w-])"# + uuid + #"(?![\w-])"#, options: .caseInsensitive)
            let missingValue = try NSRegularExpression(
                pattern: field + #"(?:nil\b|null\b|none\b|\(null\)|<null>|<nil>|<redacted>|redacted\b|""|'')"#,
                options: .caseInsensitive)
            let otherField = try NSRegularExpression(
                pattern: #"\b(?!rawValue\b)[a-z_][a-z0-9_]*["']?[ \t]*[:=]"#, options: .caseInsensitive)
            let label = try NSRegularExpression(pattern: field, options: .caseInsensitive)
            let available = Set(devices.compactMap(UUID.init(uuidString:)))
            // DAT also exposes opaque strings. Check literal bytes separately
            // from UUID syntax. A substring alone cannot identify its field.
            let opaque = Set(devices.lazy.filter { !$0.isEmpty && UUID(uuidString: $0) == nil }.map { Data($0.utf8) })
            var remainingOpaque = opaque
            var isolated = Set<Data>()
            var fieldValues = Set<Data>()
            var counts = Self(files: snapshot.contents.count, known: available.count, devices: devices.count)
            var seen = Set<UUID>()
            var matched = Set<UUID>()
            for data in snapshot.contents {
                let text = String(decoding: data, as: UTF8.self)
                remainingOpaque = remainingOpaque.filter { data.range(of: $0) == nil }
                let source = text as NSString
                let range = NSRange(location: 0, length: source.length)
                let observed = DiagnosticMatches.scan(text: text, candidates: opaque)
                isolated.formUnion(observed.isolated)
                fieldValues.formUnion(observed.fields)
                // A direct value in a long wrapper can fall outside the original
                // proximity window. Count each occurrence once across both.
                var offsets = observed.uuidFields
                counts.direct += offsets.count
                nearby.enumerateMatches(in: text, range: range) { match, _, _ in
                    guard let match, offsets.insert(match.range(at: 1).location).inserted else { return }
                    if missingValue.firstMatch(in: text, options: .anchored, range: match.range) != nil {
                        counts.missing += 1
                    } else if let prefix = label.firstMatch(in: text, options: .anchored, range: match.range) {
                        let start = NSMaxRange(prefix.range)
                        let gap = NSRange(location: start, length: match.range(at: 1).location - start)
                        if otherField.firstMatch(in: text, range: gap) != nil { counts.elsewhere += 1 }
                    }
                }
                for offset in offsets {
                    let span = NSRange(location: offset, length: 36)
                    guard let value = UUID(uuidString: source.substring(with: span)) else { return nil }
                    counts.nearby += 1
                    seen.insert(value)
                    if available.contains(value),
                        token.firstMatch(in: text, options: [.anchored, .withTransparentBounds], range: span) != nil {
                        matched.insert(value)
                    }
                }
            }
            counts.distinct = seen.count
            counts.matched = matched.count
            counts.opaqueHits = opaque.count - remainingOpaque.count
            counts.opaqueIsolated = isolated.count
            counts.opaqueFields = fieldValues.count
            return counts
        } catch {
            return nil
        }
    }
}

final class DiagnosticRetentionTests: XCTestCase {
    #if targetEnvironment(simulator)
        private func scan(_ data: Data, devices: [String] = []) throws -> DiagnosticCounts? {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let logs = root.appendingPathComponent("MetaWearablesDAT/Logs")
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            try data.write(to: logs.appendingPathComponent("fixture.log"))
            return DiagnosticCounts.read(in: root, devices: devices)
        }

        func testOnlyDistinctNearbyUUIDsCanMatchAvailableDevices() throws {
            let first = UUID().uuidString
            let other = UUID().uuidString
            let log = """
                deviceId: \(first.lowercased())
                deviceIdentifier = Optional(\(first))
                deviceId: nil taskID=\(UUID().uuidString)
                requestID=\(other)
                """
            let values = [first, first.lowercased(), other, "unrecognized"]
            XCTAssertEqual(try scan(Data(log.utf8), devices: values),
                           DiagnosticCounts(files: 1, nearby: 3, distinct: 2, direct: 2, known: 2, matched: 1,
                                            missing: 1, devices: 4))
            XCTAssertEqual(try scan(Data(log.utf8)),
                           DiagnosticCounts(files: 1, nearby: 3, distinct: 2, direct: 2, missing: 1))
        }

        func testEmbeddedOrIncompleteFieldsDoNotProveAnExactDeviceValue() throws {
            let fixture = #"""
                deviceId="u7 extra"
                deviceId="u7,more"
                deviceId="u7
                msg="deviceId: u7"
                other-deviceId: u7
                """#
            let sample = try XCTUnwrap(scan(Data(fixture.utf8), devices: ["u7"]))
            XCTAssertEqual(sample.opaqueHits, 1)
            XCTAssertEqual(sample.opaqueFields, 0)
        }

        func testOpaqueDeviceValuesCountOnlyDistinctLiteralByteSequences() throws {
            let value = "opaque:[a-z].*"
            let log = "field=\(value)\nfield=\(value)\nother=opaque:z"
            let list = [value, value, value.uppercased(), "opaque:[a-z]+", "", "unrelated"]
            XCTAssertEqual(try scan(Data(log.utf8), devices: list),
                           DiagnosticCounts(files: 1, devices: 6, opaqueHits: 1, opaqueIsolated: 1))
        }

        func testOpaqueSubstringDoesNotEstablishDeviceFieldSyntax() throws {
            let first = UUID().uuidString
            let second = "opaque-\(first)"
            let log = "request=\(second)-extra\ndeviceId: \(first)"
            XCTAssertEqual(try scan(Data(log.utf8), devices: [first, second]),
                           DiagnosticCounts(files: 1, nearby: 1, distinct: 1, direct: 1, known: 1, matched: 1,
                                            devices: 2, opaqueHits: 1))
        }

        func testOpaqueFieldsRequireAnExactValueAndRecognizedLabel() throws {
            let id = "unit-1a.23[4]"
            let log = """
                deviceId: \(id)-extra
                deviceIdentifier: nil other=\(id)
                deviceId: \(id.uppercased())
                """
            let devices = [id, "unit-1a", id]
            XCTAssertEqual(try scan(Data(log.utf8), devices: devices),
                           DiagnosticCounts(files: 1, devices: 3, opaqueHits: 2, opaqueIsolated: 1))
            let direct = log + "\n\"deviceId\":\"\(id)\"\ndeviceIdentifier: Optional(\(id))"
            XCTAssertEqual(try scan(Data(direct.utf8), devices: devices),
                           DiagnosticCounts(files: 1, devices: 3, opaqueHits: 2, opaqueIsolated: 1, opaqueFields: 1))
        }

        func testMissingValuesAndOtherFieldsStaySeparateFromDirectIDs() throws {
            let id = UUID().uuidString
            let labels = ["deviceId: nil taskID=", "deviceId: <redacted> sessionID=",
                          "deviceIdentifier: ", "deviceId: unknown tag=", "deviceId: unfamiliar "]
            let log = labels.map { $0 + id }.joined(separator: "\n")
            let counts = try scan(Data(log.utf8), devices: [id, "opaque"])
            XCTAssertEqual(counts, DiagnosticCounts(files: 1, nearby: 5, distinct: 1, direct: 1,
                                                    known: 1, matched: 1, missing: 2, elsewhere: 1, devices: 2))
        }

        func testEmbeddedUUIDFragmentsDoNotCountAsIdentityMatches() throws {
            let id = UUID().uuidString
            let text = "deviceId: 1\(id)\ndeviceId: \(id)-extra"
            XCTAssertEqual(try scan(Data(text.utf8), devices: [id]),
                           DiagnosticCounts(files: 1, nearby: 2, distinct: 1, direct: 0, known: 1, matched: 0, devices: 1))
        }

        func testWideWrapperCountsDirectValueExactlyOnce() throws {
            let id = UUID().uuidString
            let log = "deviceId: Optional(DeviceIdentifier(rawValue:          \"\(id)\"))"
            XCTAssertEqual(try scan(Data(log.utf8), devices: [id]),
                           DiagnosticCounts(files: 1, nearby: 1, distinct: 1, direct: 1, known: 1, matched: 1, devices: 1))
        }

        func testUnsupportedLogEncodingIsInconclusive() throws {
            XCTAssertNil(try scan(Data([0xff, 0xfb, 0xee])))
            XCTAssertNil(try scan(try XCTUnwrap("fixture".data(using: .utf16LittleEndian))))
        }

        func testOnlyCountsDeviceFieldsInExpectedLogs() throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let logs = root.appendingPathComponent("MetaWearablesDAT/Logs")
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            XCTAssertNil(DiagnosticCounts.read(in: root))
            let id = UUID().uuidString
            let text = """
                deviceId: Optional(\(id))
                "device_id":"\(id.lowercased())"
                Device Identifier = \(UUID().uuidString)
                deviceId: redacted
                task \(UUID().uuidString)
                deviceId: nil, taskID=\(UUID().uuidString)
                deviceId: nil taskID=\(id)
                deviceId: 1\(id)
                deviceId: \(id)-extra
                deviceId: Optional(DeviceIdentifier(rawValue: "\(id)"))
                deviceId: <\(id)>
                """
            try text.write(to: logs.appendingPathComponent("one.log"), atomically: true, encoding: .utf8)
            try text.write(to: logs.appendingPathComponent("ignore.txt"), atomically: true, encoding: .utf8)
            let other = logs.appendingPathComponent("two.log")
            try "requestID=\(id)".write(to: other, atomically: true, encoding: .utf8)
            XCTAssertEqual(DiagnosticCounts.read(in: root),
                           DiagnosticCounts(files: 2, nearby: 8, distinct: 2, direct: 5, missing: 1))
            let writer = try FileHandle(forWritingTo: other)
            try writer.truncate(atOffset: 8 * 1024 * 1024 + 1)
            try writer.close()
            XCTAssertNil(DiagnosticCounts.read(in: root))
            try Data().write(to: other)
            try FileManager.default.removeItem(at: logs.appendingPathComponent("one.log"))
            XCTAssertEqual(DiagnosticCounts.read(in: root), DiagnosticCounts(files: 1))
            try FileManager.default.createSymbolicLink(at: logs.appendingPathComponent("link.log"), withDestinationURL: other)
            XCTAssertNil(DiagnosticCounts.read(in: root))
        }
    #elseif DEBUG
        @MainActor private static var sampled = false

        @MainActor
        func testOnDeviceReportClear() async throws {
            guard ProcessInfo.processInfo.environment["CV_RETENTION_CHECK"] == "1" else {
                throw XCTSkip("Run the opt-in retention check on a previously paired test iPhone.")
            }
            guard !Self.sampled else { return XCTFail("Expected a new app process.") }
            Self.sampled = true
            guard UserDefaults.standard.bool(forKey: "glassesSetUp") else {
                return XCTFail("Use an iPhone previously set up for glasses.")
            }
            let configuration = Bundle.main.object(forInfoDictionaryKey: "MWDAT") as? [String: Any]
            let analytics = configuration?["Analytics"] as? [String: Any]
            guard analytics?["OptOut"] as? Bool == true else { return XCTFail("Expected DAT analytics opt-out.") }
            let environment = ProcessInfo.processInfo.environment
            guard let step = environment["CV_RETENTION_STEP"], ["1", "2"].contains(step),
                let encoded = environment["CV_RETENTION_KEY"], let key = Data(base64Encoded: encoded), key.count == 32,
                UserDefaults.standard.bool(forKey: "deferGlassesAtLaunch"),
                TaskDesk().credential == nil else { return XCTFail("Expected an isolated local test launch.") }
            let marker = URL.cachesDirectory.appendingPathComponent(".cv-diagnostic-test-baseline")
            // Discard only a previous interrupted test's single-use marker.
            if step == "1", unlink(marker.path) != 0 && errno != ENOENT {
                return XCTFail("Test marker cleanup failed.")
            }
            try await Task.sleep(for: .seconds(2))
            guard let initial = DiagnosticSnapshot.read(in: .cachesDirectory) else {
                return XCTFail("No stable initial SDK sample.")
            }
            var continuity = [0, 0, 0, 0, 0]
            if step == "2" {
                guard let comparison = initial.consumeBaseline(at: marker, key: key) else {
                    return XCTFail("No valid previous test sample.")
                }
                continuity = [comparison.prior, comparison.unchanged, comparison.appended,
                              comparison.changed, comparison.missing]
            }
            // Already configured invalidates the pre-configuration observation.
            do { try Wearables.configure() } catch {
                return XCTFail("Expected first DAT configuration in this process.")
            }
            for _ in 0..<25 where Wearables.shared.devices.isEmpty {
                try await Task.sleep(for: .milliseconds(200))
            }
            let devices = Wearables.shared.devices
            guard !devices.isEmpty, let start = DiagnosticCounts.scan(initial, devices: devices),
                let before = DiagnosticCounts.read(in: .cachesDirectory, devices: devices) else {
                return XCTFail("Missing paired roster or stable configured sample.")
            }
            let log = FieldLog()
            let synthetic = UUID()
            log.glassesBattery = { .init(connection: synthetic, percent: 90) }
            log.firmware = synthetic.uuidString
            log.start()
            log.record("Opening Glasses")
            log.record("deviceId: \(synthetic.uuidString)")
            log.stop()
            XCTAssertTrue(log.report.contains("Opening Glasses"))
            XCTAssertFalse(log.report.localizedCaseInsensitiveContains(synthetic.uuidString))
            log.clear()
            XCTAssertTrue(log.report.isEmpty && log.entries.isEmpty && log.history.isEmpty)
            guard let final = DiagnosticSnapshot.read(in: .cachesDirectory),
                let after = DiagnosticCounts.scan(final, devices: devices) else {
                return XCTFail("Missing, unreadable or unsupported diagnostics after report clear.")
            }
            var saved = 0
            if step == "1" {
                guard final.nonempty > 0, final.saveBaseline(at: marker, key: key) else {
                    return XCTFail("No nonempty baseline saved.")
                }
                saved = final.nonempty
            }
            // Matching counts are an observation, never a pass condition for SDK data removal.
            func summary(_ sample: DiagnosticCounts) -> String {
                [sample.files, sample.nearby, sample.distinct, sample.direct, sample.known, sample.matched,
                 sample.missing, sample.elsewhere, sample.devices, sample.opaqueHits,
                 sample.opaqueIsolated, sample.opaqueFields]
                    .map(String.init).joined(separator: ",")
            }
            let prior = continuity.map(String.init).joined(separator: ",")
            print("CVRetention start=\(summary(start)) before=\(summary(before)) after=\(summary(after))")
            print("CVContinuity old=\(initial.olderThanHour) saved=\(saved) prior=\(prior)")
        }
    #endif
}
