import Darwin
import Foundation

/// Only the temporary restart probe uses this domain. A lease survives both
/// forced exits, while the Keychain account and invitation stay unique per run.
struct RestartStorage {
    private enum Failure: Error { case invalid }
    private let directory: URL
    private let owner: URL
    private let identity: Data
    let account: String
    let suite: String
    let prefs: UserDefaults
    let prefix: String
    let invitation: URL

    init(run: String, directory: URL) throws {
        guard directory.isFileURL, run.wholeMatch(of: #/[0-9a-f]{32}/#) != nil else { throw Failure.invalid }
        self.directory = directory
        owner = directory.appendingPathComponent(".cv-restart-owner")
        identity = Data(run.utf8)
        account = "cv.test.restart." + run
        prefix = "cv-restart-" + run + "-"
        invitation = directory.appendingPathComponent(".cv-restart-\(run).json")
        #if os(macOS)
            // Keep the command-line fixture's plist inside its temporary directory.
            suite = directory.appendingPathComponent("cv.test.restart.fixture").path
        #else
            suite = "cv.test.restart.fixture"
        #endif
        guard let defaults = UserDefaults(suiteName: suite) else { throw Failure.invalid }
        prefs = defaults
    }

    private func requireEmpty() throws {
        guard prefs.synchronize(), (prefs.persistentDomain(forName: suite) ?? [:]).isEmpty else { throw Failure.invalid }
    }

    func claim() throws {
        try requireEmpty()
        try identity.write(to: owner, options: .withoutOverwriting)
        try requireOwner()
    }

    func requireOwner() throws {
        guard try contents(of: owner, limit: 32) == identity else { throw Failure.invalid }
    }

    /// Completion must prove that the real task controller already cleared the receipt.
    func finish() throws {
        try requireOwner()
        try requireEmpty()
        try remove(owner)
    }

    func cleanup() throws {
        // A partial upload can precede the claim. These paths belong only to this run.
        try removeInvitation()
        try clearReceipts()
        guard let bytes = try contents(of: owner, limit: 32) else {
            try requireEmpty()
            return
        }
        guard bytes == identity else { throw Failure.invalid }
        prefs.removePersistentDomain(forName: suite)
        try finish()
    }

    func readInvitation() throws -> Data {
        guard let data = try contents(of: invitation, limit: 4096) else { throw Failure.invalid }
        return data
    }

    func removeInvitation() throws { try remove(invitation) }

    func clearReceipts() throws {
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            let name = file.lastPathComponent
            guard name.hasPrefix(prefix),
                let match = name.dropFirst(prefix.count).wholeMatch(
                    of: #/([1-9][0-9]{0,9})-(ready|declined|verified|cleaned|failed[a-z]{1,26})-(0|[1-9][0-9]{0,3})/#),
                let pid = Int32(match.1), pid > 1, let count = Int(match.3), count <= 1021,
                (match.2 == "cleaned" || match.2.hasPrefix("failed")) == (count == 0)
            else { continue }
            try remove(file, empty: true)
        }
    }

    private func contents(of url: URL, limit: Int) throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw Failure.invalid
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
            (0...limit).contains(Int(info.st_size))
        else { throw Failure.invalid }
        var data = Data(count: limit + 1)
        let n = data.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        guard n == info.st_size else { throw Failure.invalid }
        return data.prefix(n)
    }

    private func remove(_ url: URL, empty: Bool = false) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return }
            throw Failure.invalid
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
            !empty || info.st_size == 0, unlink(url.path) == 0
        else { throw Failure.invalid }
    }
}
