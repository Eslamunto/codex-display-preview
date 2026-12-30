// Compile with ios/Probes/RestartStorage.swift. All files, including preferences, are temporary.
import Foundation

@main
enum RestartStorageFixtures {
    private enum Failure: Error { case unexpectedResult }

    static func main() {
        do {
            try fixtures()
            print("PASS · Restart ownership and cleanup with temporary preferences")
        } catch {
            print("FAIL · Restart storage checks")
            exit(1)
        }
    }

    private static func check(_ condition: Bool) throws {
        guard condition else { throw Failure.unexpectedResult }
    }

    private static func reject(_ operation: () throws -> Void) throws {
        do { try operation() } catch { return }
        throw Failure.unexpectedResult
    }

    private static func fixtures() throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fs.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: root) }
        let first = String(repeating: "a1", count: 16)
        let second = String(repeating: "b2", count: 16)
        func store(_ run: String) throws -> RestartStorage {
            try RestartStorage(run: run, directory: root)
        }
        let a = try store(first)
        let b = try store(second)
        let owner = root.appendingPathComponent(".cv-restart-owner")
        try check(a.suite == root.appendingPathComponent("cv.test.restart.fixture").path && a.suite == b.suite)
        try check(a.account == "cv.test.restart." + first && b.account != a.account)
        try check(a.invitation.lastPathComponent == ".cv-restart-\(first).json" && a.invitation != b.invitation)
        for bad in ["", first.uppercased(), String(first.dropLast()), first + "0", first + "/..", first + "\n"] {
            try reject { _ = try store(bad) }
        }

        // A claim must be exclusive while the domain is empty and while a task is pending.
        try a.claim()
        try check(try Data(contentsOf: owner) == Data(first.utf8))
        try reject { try a.claim() }
        try reject { try b.claim() }
        a.prefs.set("pending", forKey: "pendingTask")
        try check(a.prefs.synchronize())
        try reject { try b.requireOwner() }
        try reject { try b.cleanup() }
        try reject { try a.finish() }
        let restored = try store(first)
        try restored.requireOwner()
        try check(restored.prefs.string(forKey: "pendingTask") == "pending")
        restored.prefs.removeObject(forKey: "pendingTask")
        try restored.finish()
        try reject { try a.requireOwner() }

        // An interruption can leave just a partial invitation or an owned pending task.
        let payload = Data("synthetic".utf8)
        try payload.write(to: a.invitation)
        try check(try a.readInvitation() == payload)
        try payload.write(to: b.invitation)
        try a.cleanup()
        try check(!fs.fileExists(atPath: a.invitation.path))
        try b.claim()
        b.prefs.set("pending", forKey: "pendingTask")
        try reject { try a.cleanup() }
        try check(try b.readInvitation() == payload)
        try check(b.prefs.string(forKey: "pendingTask") == "pending")
        try b.cleanup()
        try check(!fs.fileExists(atPath: owner.path) && !fs.fileExists(atPath: b.invitation.path))
        try a.claim()
        try a.finish()

        // Lost lease or an invalid lease must not authorize deletion of an old receipt.
        a.prefs.set("orphan", forKey: "pendingTask")
        try reject { try b.claim() }
        try reject { try b.cleanup() }
        try check(a.prefs.string(forKey: "pendingTask") == "orphan")
        a.prefs.removeObject(forKey: "pendingTask")
        try payload.write(to: owner)
        try reject { try a.cleanup() }
        try check(try Data(contentsOf: owner) == payload)
        try fs.removeItem(at: owner)

        let labels = ["ready-3", "declined-32", "verified-1021", "failedinvitation-0", "cleaned-0"]
        let receipts = labels.map { root.appendingPathComponent(a.prefix + "32-" + $0) }
        let foreign = root.appendingPathComponent(b.prefix + "32-ready-3")
        let extra = root.appendingPathComponent(a.prefix + "32-ready-3-extra")
        let impossible = root.appendingPathComponent(a.prefix + "32-verified-1022")
        for url in receipts + [foreign, extra, impossible] { try Data().write(to: url) }
        try a.clearReceipts()
        try check(receipts.allSatisfy { !fs.fileExists(atPath: $0.path) })
        try check(fs.fileExists(atPath: foreign.path) && fs.fileExists(atPath: extra.path))
        try check(fs.fileExists(atPath: impossible.path))
        try payload.write(to: receipts[0])
        try reject { try a.clearReceipts() }
        try check(try Data(contentsOf: receipts[0]) == payload)
        try fs.removeItem(at: receipts[0])

        try Data(count: 4097).write(to: a.invitation)
        try reject { _ = try a.readInvitation() }
        try a.removeInvitation()

        // Never follow a link or recursively remove a directory disguised as a receipt.
        let source = root.appendingPathComponent("source")
        try Data(first.utf8).write(to: source)
        try fs.createSymbolicLink(at: owner, withDestinationURL: source)
        try reject { try a.requireOwner() }
        try reject { try a.cleanup() }
        try fs.createSymbolicLink(at: a.invitation, withDestinationURL: source)
        try reject { _ = try a.readInvitation() }
        try reject { try a.removeInvitation() }
        try fs.linkItem(at: source, to: receipts[0])
        try reject { try a.clearReceipts() }
        try fs.removeItem(at: receipts[0])
        try fs.createDirectory(at: receipts[0], withIntermediateDirectories: false)
        let inside = receipts[0].appendingPathComponent("inside")
        try payload.write(to: inside)
        try reject { try a.clearReceipts() }
        try check(try Data(contentsOf: inside) == payload)
        try check(try Data(contentsOf: source) == Data(first.utf8))
    }
}
