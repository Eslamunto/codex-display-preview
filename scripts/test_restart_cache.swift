// Compile with ios/Tests/RestartCache.swift. Only synthetic files are scanned.
import Foundation

@main
enum RestartCacheFixtures {
    private enum Failure: Error { case unexpectedResult }

    static func main() {
        do {
            try fixtures()
            print("PASS · Restart cache checks with temporary files")
        } catch {
            print("FAIL · Restart cache checks")
            exit(1)
        }
    }

    private static func fixtures() throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = root.appendingPathComponent("cache")
        let nested = cache.appendingPathComponent(".hidden")
        try fs.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? fs.removeItem(at: root) }
        let other = root.appendingPathComponent("outside")
        try fs.createDirectory(at: other, withIntermediateDirectories: true)
        let unrelated = other.appendingPathComponent("unrelated")
        let marker = Data([0xff, 0xd8, 0x00, 0xa3, 0xff, 0xd9])
        let markers = [Data("generated".utf8), marker]
        try marker.write(to: unrelated)
        let file = nested.appendingPathComponent("fixture")
        try Data().write(to: cache.appendingPathComponent("empty"))
        var data = Data(repeating: 0, count: 65533)
        try data.write(to: file)
        guard try RestartCache.inspect(roots: [cache], markers: markers) == 2 else { throw Failure.unexpectedResult }
        func expectFailure(_ directory: URL, _ terms: [Data], after roots: [URL] = []) throws {
            do {
                _ = try RestartCache.inspectRoots(roots: roots + [directory], markers: terms)
            } catch { return }
            throw Failure.unexpectedResult
        }
        try expectFailure(cache, [Data()])
        try expectFailure(root, markers)
        try expectFailure(file, markers)
        let empty = root.appendingPathComponent("empty")
        try fs.createDirectory(at: empty, withIntermediateDirectories: false)
        try expectFailure(other, markers, after: [cache, empty])
        try Data().write(to: unrelated)
        let roots = [cache, empty, other]
        guard try RestartCache.inspect(roots: roots, markers: markers) == 3,
            try RestartCache.inspectRoots(roots: roots, markers: markers) == [2, 0, 1]
        else { throw Failure.unexpectedResult }
        data.append(marker)
        try data.write(to: file)
        try expectFailure(cache, markers)
        try Data("a generated draft".utf8).write(to: file)
        try expectFailure(cache, markers)
        func sparseFile(_ url: URL, size: UInt64) throws {
            try Data().write(to: url)
            let writer = try FileHandle(forWritingTo: url)
            defer { try? writer.close() }
            try writer.truncate(atOffset: size)
        }
        try sparseFile(file, size: 8 * 1024 * 1024 + 1)
        try expectFailure(cache, markers)
        try fs.removeItem(at: file)
        try expectFailure(file, markers)
        try fs.linkItem(at: unrelated, to: file)
        try expectFailure(cache, markers)
        try fs.removeItem(at: file)
        try fs.createSymbolicLink(at: file, withDestinationURL: other)
        try expectFailure(cache, markers)
        try expectFailure(file, markers)

        // Split the limits across two individually valid directories, including both roots.
        for n in 0..<1021 {
            try Data().write(to: empty.appendingPathComponent(String(n)))
        }
        guard try RestartCache.inspect(roots: [empty, other], markers: markers) == 1022 else {
            throw Failure.unexpectedResult
        }
        try Data([0]).write(to: other.appendingPathComponent("extra"))
        try expectFailure(other, markers, after: [empty])

        let large = root.appendingPathComponent("large")
        try fs.createDirectory(at: large, withIntermediateDirectories: false)
        for n in 0..<4 {
            try sparseFile(large.appendingPathComponent(String(n)), size: 8 * 1024 * 1024)
        }
        guard try RestartCache.inspect(roots: [large], markers: markers) == 4 else {
            throw Failure.unexpectedResult
        }
        try expectFailure(other, markers, after: [large])
    }
}
