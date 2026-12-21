import Foundation

/// Throwaway `UserDefaults` suites for tests.
///
/// The preferences daemon writes a suite's file in `~/Library/Preferences` again after a test deletes it, so every run
/// left files there. A suite named by a path has its file at that path instead. These are all in one temporary folder,
/// which is deleted when the test process exits.
enum TestDefaults {
    private static let folder: URL = {
        let folder = FileManager.default.temporaryDirectory.appending(path: "imcp-test-defaults-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // An exit handler and not a test observer, because XCTest only lets observers register on the main thread.
        atexit { TestDefaults.deleteFolder() }
        return folder
    }()

    /// The suite with this name. Use it wherever a test would call `UserDefaults(suiteName:)`.
    static func suite(named name: String) -> UserDefaults? {
        Suite(suiteName: path(of: name))
    }

    /// What code under test passes to `UserDefaults(suiteName:)` to open the suite with this name.
    static func path(of name: String) -> String {
        folder.appending(path: name).path(percentEncoded: false)
    }

    private static func deleteFolder() {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Finds a suite by the name the test gave it.
    private final class Suite: UserDefaults {
        override func removePersistentDomain(forName name: String) {
            super.removePersistentDomain(forName: TestDefaults.path(of: name))
        }
    }
}
