import CryptoKit
import Darwin
import Foundation

/// Test bundle only. Raw bytes and filesystem metadata stay in the current process.
struct DiagnosticSnapshot {
    private struct File {
        let identity: Data
        let bytes: Data
        let older: Bool
    }

    private let files: [File]
    var contents: [Data] { files.map(\.bytes) }
    var olderThanHour: Int { files.filter(\.older).count }
    var nonempty: Int { files.filter { !$0.bytes.isEmpty }.count }

    private static let limit = 8 * 1024 * 1024
    private static let flags = O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC

    private static func stable(_ fd: Int32, _ before: stat) -> Bool {
        var after = stat()
        return fstat(fd, &after) == 0 && before.st_size == after.st_size && before.st_nlink == after.st_nlink
            && before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec
            && before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec
            && before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec
            && before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec
    }

    private static func readFile(_ fd: Int32, limit: Int) -> (Data, stat)? {
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            info.st_nlink == 1, info.st_size >= 0, info.st_size <= limit else { return nil }
        do {
            let bytes = try handle.read(upToCount: Int(info.st_size) + 1) ?? Data()
            guard bytes.count == info.st_size, stable(fd, info) else { return nil }
            return (bytes, info)
        } catch {
            return nil
        }
    }

    static func read(in caches: URL, now: Date = Date()) -> DiagnosticSnapshot? {
        guard caches.isFileURL, !caches.path.utf8.contains(0) else { return nil }
        let root = open(caches.path, flags | O_DIRECTORY)
        guard root >= 0 else { return nil }
        defer { close(root) }
        let sdk = openat(root, "MetaWearablesDAT", flags | O_DIRECTORY)
        guard sdk >= 0 else { return nil }
        defer { close(sdk) }
        let logs = openat(sdk, "Logs", flags | O_DIRECTORY)
        guard logs >= 0 else { return nil }
        defer { close(logs) }
        let copy = dup(logs)
        guard copy >= 0 else { return nil }
        guard let stream = fdopendir(copy) else {
            close(copy)
            return nil
        }
        defer { closedir(stream) }
        var directory = stat()
        guard fstat(logs, &directory) == 0 else { return nil }
        var files = [File]()
        var remaining = limit
        for _ in 0...1024 {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0, !files.isEmpty, stable(logs, directory) else { return nil }
                return DiagnosticSnapshot(files: files)
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                String(validatingUTF8: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
            }
            guard let name else { return nil }
            guard (name as NSString).pathExtension.lowercased() == "log" else { continue }
            guard files.count < 32,
                let (bytes, info) = readFile(openat(logs, name, flags), limit: remaining),
                !bytes.contains(0), String(data: bytes, encoding: .utf8) != nil else { return nil }
            remaining -= bytes.count
            let birth = info.st_birthtimespec
            let created = Double(birth.tv_sec) + Double(birth.tv_nsec) / 1e9
            let identity = "\(info.st_dev):\(info.st_ino):\(birth.tv_sec):\(birth.tv_nsec)"
            files.append(File(identity: Data(identity.utf8), bytes: bytes,
                              older: birth.tv_sec > 0 && now.timeIntervalSince1970 - created > 3600))
        }
        return nil
    }

    // Each row contains a file identity tag, a four-byte length and a content tag.
    // Authenticate the complete list separately, including the zero-row case.
    private static let rowSize = 32 + 4 + 32
    private func tag(_ kind: UInt8, _ data: Data, _ key: Data) -> Data {
        var mac = HMAC<SHA256>(key: SymmetricKey(data: key))
        mac.update(data: Data([kind]))
        mac.update(data: data)
        return Data(mac.finalize())
    }

    func saveBaseline(at url: URL, key: Data) -> Bool {
        guard key.count == 32, url.isFileURL, !url.path.utf8.contains(0) else { return false }
        var rows = Data()
        for file in files where !file.bytes.isEmpty {
            rows.append(tag(1, file.identity, key))
            withUnsafeBytes(of: UInt32(file.bytes.count).bigEndian) { rows.append(contentsOf: $0) }
            rows.append(tag(2, file.bytes, key))
        }
        rows.append(tag(3, rows, key))
        do {
            try rows.write(to: url, options: [.withoutOverwriting, .completeFileProtection])
            return true
        } catch {
            return false
        }
    }

    func consumeBaseline(at url: URL, key: Data) ->
        (prior: Int, unchanged: Int, appended: Int, changed: Int, missing: Int)?
    {
        guard url.isFileURL, !url.path.utf8.contains(0) else { return nil }
        let fd = open(url.path, Self.flags)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            close(fd)
            return nil
        }
        let sample = Self.readFile(fd, limit: 32 * Self.rowSize + 32)
        guard unlink(url.path) == 0, key.count == 32, let (manifest, _) = sample,
            manifest.count >= 32, (manifest.count - 32) % Self.rowSize == 0 else { return nil }
        var rows = manifest.dropLast(32)
        guard HMAC<SHA256>.isValidAuthenticationCode(manifest.suffix(32), authenticating: Data([3]) + rows,
                                                     using: SymmetricKey(data: key)) else { return nil }
        var current = [Data: Data]()
        for file in files {
            guard current.updateValue(file.bytes, forKey: tag(1, file.identity, key)) == nil else { return nil }
        }
        let prior = rows.count / Self.rowSize
        var unchanged = 0, appended = 0, changed = 0, missing = 0
        while !rows.isEmpty {
            let row = rows.prefix(Self.rowSize)
            rows = rows.dropFirst(Self.rowSize)
            let size = row.dropFirst(32).prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            guard (1...Self.limit).contains(size) else { return nil }
            guard let bytes = current[row.prefix(32)] else {
                missing += 1
                continue
            }
            if bytes.count < size || tag(2, bytes.prefix(size), key) != row.suffix(32) {
                changed += 1
            } else if bytes.count == size {
                unchanged += 1
            } else {
                appended += 1
            }
        }
        return (prior, unchanged, appended, changed, missing)
    }
}
