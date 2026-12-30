#if targetEnvironment(simulator)
import XCTest

final class DiagnosticSnapshotTests: XCTestCase {
    private let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var logs: URL { root.appendingPathComponent("MetaWearablesDAT/Logs") }
    private var baseline: URL { root.appendingPathComponent("baseline") }
    private let key = Data(repeating: 17, count: 32)
    private let manager = FileManager.default

    override func setUpWithError() throws {
        try manager.createDirectory(at: logs, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try manager.removeItem(at: root)
    }

    @discardableResult private func write(_ text: String, _ name: String = "sample.log") throws -> URL {
        let url = logs.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    func testCreationAgeAndNonemptyCountAreIndependent() throws {
        try write("one", "one.LOG")
        try write("")
        try write("ignored", "other.txt")
        let sample = try XCTUnwrap(DiagnosticSnapshot.read(in: root))
        XCTAssertEqual(sample.contents.count, 2)
        XCTAssertEqual(sample.nonempty, 1)
        XCTAssertEqual(sample.olderThanHour, 0)
        XCTAssertEqual(DiagnosticSnapshot.read(in: root, now: Date().addingTimeInterval(7200))?.olderThanHour, 2)
    }

    func testRenameAppendRewriteAndTruncateAreDistinctFromReplacement() throws {
        let renamed = try write("a", "one.log")
        let append = try write("b", "two.log")
        let rewrite = try write("c", "three.log")
        let truncate = try write("d", "four.log")
        let replaced = try write("e", "five.log")
        try write("")
        let first = try XCTUnwrap(DiagnosticSnapshot.read(in: root))
        XCTAssertTrue(first.saveBaseline(at: baseline, key: key))
        try manager.moveItem(at: renamed, to: logs.appendingPathComponent("moved.log"))
        for (url, text) in [(append, "bc"), (rewrite, "x"), (truncate, "")] {
            let writer = try FileHandle(forWritingTo: url)
            defer { try? writer.close() }
            try writer.truncate(atOffset: 0)
            try writer.write(contentsOf: Data(text.utf8))
        }
        try Data("e".utf8).write(to: replaced, options: .atomic)
        let second = try XCTUnwrap(DiagnosticSnapshot.read(in: root))
        let result = try XCTUnwrap(second.consumeBaseline(at: baseline, key: key))
        XCTAssertEqual(result.prior, 5)
        XCTAssertEqual(result.unchanged, 1)
        XCTAssertEqual(result.appended, 1)
        XCTAssertEqual(result.changed, 2)
        XCTAssertEqual(result.missing, 1)
        XCTAssertFalse(manager.fileExists(atPath: baseline.path))
        XCTAssertNil(second.consumeBaseline(at: baseline, key: key))
    }

    func testBaselineIsPrivateAuthenticatedAndSingleUse() throws {
        let marker = "synthetic long private marker"
        try write(marker)
        let sample = try XCTUnwrap(DiagnosticSnapshot.read(in: root))
        XCTAssertFalse(sample.saveBaseline(at: baseline, key: Data()))
        XCTAssertTrue(sample.saveBaseline(at: baseline, key: key))
        XCTAssertFalse(sample.saveBaseline(at: baseline, key: key))
        var encoded = try Data(contentsOf: baseline)
        XCTAssertNil(encoded.range(of: Data(marker.utf8)))
        XCTAssertNil(sample.consumeBaseline(at: baseline, key: Data(repeating: 7, count: 32)))
        XCTAssertFalse(manager.fileExists(atPath: baseline.path))
        encoded[0] ^= 1
        for invalid in [encoded, Data(), Data(repeating: 1, count: 4096)] {
            try invalid.write(to: baseline)
            XCTAssertNil(sample.consumeBaseline(at: baseline, key: key))
            XCTAssertFalse(manager.fileExists(atPath: baseline.path))
        }
    }

    func testRejectsLinksInLogTreeAndAtBaseline() throws {
        let file = try write("one")
        let sample = try XCTUnwrap(DiagnosticSnapshot.read(in: root))
        try manager.createSymbolicLink(at: baseline, withDestinationURL: file)
        XCTAssertFalse(sample.saveBaseline(at: baseline, key: key))
        XCTAssertNil(sample.consumeBaseline(at: baseline, key: key))
        XCTAssertEqual(try Data(contentsOf: file), Data("one".utf8))
        let link = logs.appendingPathComponent("link.log")
        try manager.linkItem(at: file, to: link)
        XCTAssertNil(DiagnosticSnapshot.read(in: root))
        try manager.removeItem(at: link)
        try manager.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertNil(DiagnosticSnapshot.read(in: root))
        try manager.removeItem(at: link)
        let other = root.appendingPathComponent("other")
        try manager.moveItem(at: logs, to: other)
        try manager.createSymbolicLink(at: logs, withDestinationURL: other)
        XCTAssertNil(DiagnosticSnapshot.read(in: root))
    }

    func testRejectsInvalidTextExcessBytesAndExcessFiles() throws {
        XCTAssertNil(DiagnosticSnapshot.read(in: root))
        let file = try write("test")
        for value: UInt8 in [0, 255] {
            try Data([value]).write(to: file)
            XCTAssertNil(DiagnosticSnapshot.read(in: root))
        }
        let writer = try FileHandle(forWritingTo: file)
        try writer.truncate(atOffset: 8 * 1024 * 1024 + 1)
        try writer.close()
        XCTAssertNil(DiagnosticSnapshot.read(in: root))
        try write("")
        for index in 1...31 { try write("", "\(index).log") }
        XCTAssertEqual(DiagnosticSnapshot.read(in: root)?.contents.count, 32)
        try write("", "last.log")
        XCTAssertNil(DiagnosticSnapshot.read(in: root))
    }
}
#endif
