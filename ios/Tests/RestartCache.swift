import Foundation
#if canImport(Darwin)
    import Darwin
#endif

/// Probe only. Check exact bytes in the app's own directories. Never return paths or file contents.
enum RestartCache {
    private enum Failure: Error { case incomplete, found }
    private static let flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK

    static func inspect(roots: [URL], markers: [Data]) throws -> Int {
        try inspectRoots(roots: roots, markers: markers).reduce(0, +)
    }

    /// Return regular-file counts in input order only after every root passes one shared scan.
    static func inspectRoots(roots: [URL], markers: [Data]) throws -> [Int] {
        guard (1...16).contains(roots.count), (1...16).contains(markers.count),
            markers.allSatisfy({ (1...1_048_576).contains($0.count) })
        else { throw Failure.incomplete }
        var scan = Scan(markers: markers)
        return try roots.map { root in
            guard root.isFileURL, root.path.hasPrefix("/"), !root.path.utf8.contains(0) else {
                throw Failure.incomplete
            }
            let fd = open(root.path, flags | O_DIRECTORY)
            guard fd >= 0 else { throw Failure.incomplete }
            defer { close(fd) }
            let start = scan.files
            try scan.visit(fd, depth: 0)
            return scan.files - start
        }
    }

    private struct Scan {
        let markers: [Data]
        var files = 0
        var entriesLeft = 1024
        var bytesLeft = 32 * 1024 * 1024

        mutating func visit(_ fd: Int32, depth: Int) throws {
            var before = stat()
            guard depth <= 16, entriesLeft > 0, fstat(fd, &before) == 0 else { throw Failure.incomplete }
            entriesLeft -= 1
            switch before.st_mode & S_IFMT {
            case S_IFDIR:
                try directory(fd, depth: depth)
            case S_IFREG:
                guard before.st_nlink == 1, before.st_size >= 0,
                    before.st_size <= min(bytesLeft, 8 * 1024 * 1024)
                else { throw Failure.incomplete }
                try file(fd, size: Int(before.st_size))
                files += 1
                bytesLeft -= Int(before.st_size)
            default:
                throw Failure.incomplete
            }
            var after = stat()
            guard fstat(fd, &after) == 0, before.st_size == after.st_size, before.st_nlink == after.st_nlink,
                before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
                before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec
            else { throw Failure.incomplete }
        }

        private mutating func directory(_ fd: Int32, depth: Int) throws {
            // Open children relative to the parent descriptor so a replaced path cannot redirect the scan.
            let copy = dup(fd)
            guard copy >= 0 else { throw Failure.incomplete }
            guard let stream = fdopendir(copy) else {
                close(copy)
                throw Failure.incomplete
            }
            defer { closedir(stream) }
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    guard errno == 0 else { throw Failure.incomplete }
                    return
                }
                let child = withUnsafePointer(to: &entry.pointee.d_name) { pointer -> Int32? in
                    let name = UnsafeRawPointer(pointer).assumingMemoryBound(to: CChar.self)
                    if strcmp(name, ".") == 0 || strcmp(name, "..") == 0 { return nil }
                    return openat(fd, name, flags)
                }
                guard let child else { continue }
                guard child >= 0 else { throw Failure.incomplete }
                defer { close(child) }
                try visit(child, depth: depth + 1)
            }
        }

        private func file(_ fd: Int32, size: Int) throws {
            // Include one byte beyond the observed end. Search the complete bounded buffer so a
            // JPEG or UTF-8 marker spanning two reads is still detected.
            var data = Data(count: size + 1)
            try data.withUnsafeMutableBytes { buffer in
                var offset = 0
                while offset <= size {
                    let count = read(fd, buffer.baseAddress! + offset, min(65536, size + 1 - offset))
                    guard count >= 0 else { throw Failure.incomplete }
                    if count == 0 { break }
                    offset += count
                }
                guard offset == size else { throw Failure.incomplete }
            }
            data.removeLast()
            guard !markers.contains(where: { data.range(of: $0) != nil }) else { throw Failure.found }
        }
    }
}
