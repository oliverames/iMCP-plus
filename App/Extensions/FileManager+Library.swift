import Foundation

extension FileManager {
    /// Whether an app's library in a folder can be read, or the folder can be listed and has no library yet.
    ///
    /// An app that has never been opened on a Mac has no database there, so asking only for a readable database
    /// takes an empty folder that the user granted for one without access. A database that exists and can't be
    /// read is still no access, and so is a folder that can't be listed: the sandbox hides what is in it.
    func canAccessLibrary(in directory: URL, database name: String) -> Bool {
        isReadableFile(atPath: directory.appendingPathComponent(name).path)
            || hasNoLibrary(in: directory, database: name)
    }

    /// Whether the contents of a folder can be listed.
    func canList(_ directory: URL) -> Bool {
        (try? contentsOfDirectory(atPath: directory.path)) != nil
    }

    /// Whether a folder can be listed and has no library in it.
    func hasNoLibrary(in directory: URL, database name: String) -> Bool {
        guard let names = try? contentsOfDirectory(atPath: directory.path) else { return false }
        return !names.contains(name)
    }
}
