import XCTest

/// Whether a folder that the user granted counts as access, for apps that may never have been opened on the Mac.
final class LibraryAccessTests: XCTestCase {
    private let database = "Library.db"
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LibraryAccessTests-\(UUID().uuidString)"
        )
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        try FileManager.default.removeItem(at: folder)
    }

    func testAnEmptyFolderIsAccessWithoutALibrary() {
        XCTAssertTrue(FileManager.default.canAccessLibrary(in: folder, database: database))
        XCTAssertTrue(FileManager.default.hasNoLibrary(in: folder, database: database))
    }

    func testAReadableLibraryIsAccess() throws {
        try Data().write(to: folder.appendingPathComponent(database))
        XCTAssertTrue(FileManager.default.canAccessLibrary(in: folder, database: database))
        XCTAssertFalse(FileManager.default.hasNoLibrary(in: folder, database: database))
    }

    func testAnUnreadableLibraryIsNoAccess() throws {
        let path = folder.appendingPathComponent(database).path
        XCTAssertTrue(
            FileManager.default.createFile(atPath: path, contents: Data(), attributes: [.posixPermissions: 0])
        )
        XCTAssertFalse(FileManager.default.canAccessLibrary(in: folder, database: database))
    }

    func testAFolderThatCannotBeListedIsNoAccess() throws {
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.path)
        XCTAssertFalse(FileManager.default.canAccessLibrary(in: folder, database: database))
        XCTAssertFalse(FileManager.default.hasNoLibrary(in: folder, database: database))
    }
}
