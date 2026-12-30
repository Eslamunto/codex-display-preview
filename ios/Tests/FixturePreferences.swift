#if DEBUG
    import XCTest

    /// iOS can keep a plist after removePersistentDomain. Reuse a small set of
    /// test-only names so repeated runs don't exhaust the retention scan.
    @MainActor
    final class FixturePreferences {
        private static let names = (0..<8).map { "cv.test.fixture.\($0)" }
        private static var inUse = Set<String>()
        private var closed = false
        let name: String
        let defaults: UserDefaults

        init() throws {
            name = try XCTUnwrap(Self.names.first { !Self.inUse.contains($0) }, "No free test preference domain")
            defaults = try XCTUnwrap(UserDefaults(suiteName: name))
            // A previous test process might have exited without running teardown.
            defaults.removePersistentDomain(forName: name)
            Self.inUse.insert(name)
        }

        func close() {
            guard !closed else { return }
            closed = true
            defaults.removePersistentDomain(forName: name)
            Self.inUse.remove(name)
        }
    }
#endif
