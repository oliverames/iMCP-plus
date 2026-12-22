import CryptoKit
import Foundation
import MCP
import XCTest

final class FilesDownloadTests: XCTestCase {
    func testOnlyHTTPSURLsAreTaken() throws {
        XCTAssertEqual(
            try FilesDownloadRules.validatedURL("https://example.com/a.zip").absoluteString,
            "https://example.com/a.zip"
        )
        for refused in ["http://example.com/a.zip", "ftp://example.com/a", "file:///etc/hosts", "https://", "a.zip"] {
            XCTAssertThrowsError(try FilesDownloadRules.validatedURL(refused), refused)
        }
        // Plain http only on this Mac, and only when a test asks for it.
        XCTAssertThrowsError(try FilesDownloadRules.validatedURL("http://127.0.0.1:8000/a"))
        XCTAssertNoThrow(try FilesDownloadRules.validatedURL("http://127.0.0.1:8000/a", allowLoopbackHTTP: true))
        XCTAssertThrowsError(try FilesDownloadRules.validatedURL("http://example.com/a", allowLoopbackHTTP: true))
    }

    func testRedirectsStayOnHTTPS() {
        XCTAssertTrue(FilesDownloadRules.isAllowed(URL(string: "https://cdn.example.com/x")))
        XCTAssertFalse(FilesDownloadRules.isAllowed(URL(string: "http://cdn.example.com/x")))
        XCTAssertFalse(FilesDownloadRules.isAllowed(URL(string: "data:text/plain,hi")))
        XCTAssertFalse(FilesDownloadRules.isAllowed(nil))
    }

    func testExpectedHashAndSize() throws {
        let hex = String(repeating: "AB", count: 32)
        XCTAssertEqual(try FilesDownloadRules.validatedSHA256(hex), hex.lowercased())
        XCTAssertNil(try FilesDownloadRules.validatedSHA256(nil))
        XCTAssertNil(try FilesDownloadRules.validatedSHA256(""))
        XCTAssertThrowsError(try FilesDownloadRules.validatedSHA256(String(repeating: "a", count: 63)))
        XCTAssertThrowsError(try FilesDownloadRules.validatedSHA256(String(repeating: "g", count: 64)))

        XCTAssertEqual(try FilesDownloadRules.validatedExpectedSize(1_073_741_824), 1_073_741_824)
        XCTAssertEqual(try FilesDownloadRules.validatedExpectedSize(0), 0)
        XCTAssertThrowsError(try FilesDownloadRules.validatedExpectedSize(1_073_741_825)) {
            XCTAssertEqual($0 as? FilesDownloadError, .tooLarge(1_073_741_825))
        }
        XCTAssertThrowsError(try FilesDownloadRules.validatedExpectedSize(-1))
    }

    func testSizeCapAndExpectedSize() throws {
        XCTAssertNoThrow(try FilesDownloadRules.checkTotal(1_073_741_824, expectedSize: nil))
        XCTAssertThrowsError(try FilesDownloadRules.checkTotal(1_073_741_825, expectedSize: nil)) {
            XCTAssertEqual($0 as? FilesDownloadError, .tooLarge(1_073_741_825))
        }
        XCTAssertThrowsError(try FilesDownloadRules.checkTotal(10, expectedSize: 11)) {
            XCTAssertEqual($0 as? FilesDownloadError, .sizeMismatch(expected: 11, actual: 10))
        }
    }

    func testVerifyChecksSizeAndHash() throws {
        let sha = SHA256.hash(data: Data("hello".utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertNoThrow(
            try FilesDownloadRules.verify(size: 5, sha256: sha, expectedSize: 5, expectedSHA256: sha.uppercased())
        )
        XCTAssertNoThrow(try FilesDownloadRules.verify(size: 5, sha256: sha, expectedSize: nil, expectedSHA256: nil))
        let other = String(repeating: "0", count: 64)
        XCTAssertThrowsError(
            try FilesDownloadRules.verify(size: 5, sha256: sha, expectedSize: nil, expectedSHA256: other)
        ) {
            XCTAssertEqual($0 as? FilesDownloadError, .hashMismatch(expected: other, actual: sha))
        }
        XCTAssertThrowsError(try FilesDownloadRules.verify(size: 5, sha256: sha, expectedSize: 6, expectedSHA256: nil))
    }

    func testResumeHeaders() {
        XCTAssertNil(FilesDownloadRules.rangeHeader(resumingFrom: 0))
        XCTAssertEqual(FilesDownloadRules.rangeHeader(resumingFrom: 1234), "bytes=1234-")
        XCTAssertEqual(FilesDownloadRules.ifRangeHeader(validator: "\"abc\""), "\"abc\"")
        XCTAssertNil(FilesDownloadRules.ifRangeHeader(validator: "W/\"abc\""))
        XCTAssertNil(FilesDownloadRules.ifRangeHeader(validator: nil))

        XCTAssertEqual(FilesDownloadRules.validator(etag: "\"v1\"", lastModified: "Sat, 12 Dec 2026"), "\"v1\"")
        XCTAssertEqual(
            FilesDownloadRules.validator(etag: "W/\"v1\"", lastModified: "Sat, 12 Dec 2026"),
            "Sat, 12 Dec 2026"
        )
        XCTAssertNil(FilesDownloadRules.validator(etag: nil, lastModified: nil))
    }

    func testContentRange() {
        let full = FilesDownloadRules.parseContentRange("bytes 100-199/1000")
        XCTAssertEqual(full?.start, 100)
        XCTAssertEqual(full?.end, 199)
        XCTAssertEqual(full?.total, 1000)
        let unsatisfied = FilesDownloadRules.parseContentRange("bytes */1000")
        XCTAssertNil(unsatisfied?.start)
        XCTAssertEqual(unsatisfied?.total, 1000)
        XCTAssertNil(FilesDownloadRules.parseContentRange("bytes 100-199/*")?.total)
        XCTAssertNotNil(FilesDownloadRules.parseContentRange("bytes 100-199/*"))
        for bad in ["", "items 1-2/3", "bytes 5-1/10", "bytes 1-2/x", "bytes 1-2"] {
            XCTAssertNil(FilesDownloadRules.parseContentRange(bad), bad)
        }
    }

    func testARemoteClientReachesOnlyPublicHosts() async throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/a.zip"))
        try await FilesDownloadRules.requirePublicHost(url) { _ in [[93, 184, 215, 14]] }
        // One private address among public ones is enough to refuse.
        for addresses: [[UInt8]] in [[[192, 168, 1, 1]], [[93, 184, 215, 14], [127, 0, 0, 1]], []] {
            do {
                try await FilesDownloadRules.requirePublicHost(url) { _ in addresses }
                XCTFail("allowed \(addresses)")
            } catch {
                XCTAssertEqual(error as? FilesDownloadError, .privateHost("example.com"))
            }
        }
        for address in ["https://localhost/a", "https://192.168.1.1/a", "https://nas.local/a"] {
            let url = try XCTUnwrap(URL(string: address))
            do {
                try await FilesDownloadRules.requirePublicHost(url) { _ in [[93, 184, 215, 14]] }
                XCTFail("allowed \(address)")
            } catch {
                XCTAssertEqual(error as? FilesDownloadError, .privateHost(url.host() ?? ""))
            }
        }
    }

    func testAResumedTotalComesFromTheRangeAndCannotOverflow() throws {
        XCTAssertEqual(try FilesDownloadRules.total(rangeTotal: 1000, start: 100, length: 50), 1000)
        XCTAssertEqual(try FilesDownloadRules.total(rangeTotal: nil, start: 100, length: 50), 150)
        XCTAssertNil(try FilesDownloadRules.total(rangeTotal: nil, start: 100, length: nil))
        XCTAssertThrowsError(try FilesDownloadRules.total(rangeTotal: nil, start: 100, length: .max))
    }

    func testPartNameIsStablePerURLAndPath() throws {
        let url = try FilesDownloadRules.validatedURL("https://example.com/a.zip")
        let name = FilesDownloadRules.partName(url: url, destination: "Shared/a.zip")
        XCTAssertEqual(name, FilesDownloadRules.partName(url: url, destination: "Shared/a.zip"))
        XCTAssertTrue(name.hasPrefix(".imcp-download-"))
        XCTAssertTrue(name.hasSuffix(".part"))
        XCTAssertNotEqual(name, FilesDownloadRules.partName(url: url, destination: "Shared/b.zip"))
        let other = try FilesDownloadRules.validatedURL("https://example.com/b.zip")
        XCTAssertNotEqual(name, FilesDownloadRules.partName(url: other, destination: "Shared/a.zip"))
    }

    func testHasherOverPartialFileMatchesItsBytes() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("imcp-download-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        let bytes = Data((0 ..< 300_000).map { UInt8($0 % 251) })
        try bytes.write(to: url)
        let descriptor = open(url.path, O_RDWR)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { close(descriptor) }

        let hasher = try FilesDownloadTransfer.hasher(over: descriptor, length: 200_000, chunk: 65_536)
        XCTAssertEqual(hasher.finalize(), SHA256.hash(data: bytes.prefix(200_000)))

        FilesDownloadTransfer.storeValidator("\"etag-1\"", on: descriptor)
        XCTAssertEqual(FilesDownloadTransfer.storedValidator(descriptor), "\"etag-1\"")
        FilesDownloadTransfer.storeValidator(nil, on: descriptor)
        XCTAssertNil(FilesDownloadTransfer.storedValidator(descriptor))
    }

    func testToolArguments() throws {
        let sha = String(repeating: "a", count: 64)
        let parsed = try FilesDownload.parse([
            "url": "https://example.com/a.zip", "path": "Shared/a.zip", "expectedSHA256": .string(sha),
            "expectedSize": 42, "overwrite": true,
        ])
        XCTAssertEqual(parsed.url.absoluteString, "https://example.com/a.zip")
        XCTAssertEqual(parsed.expectedSHA256, sha)
        XCTAssertEqual(parsed.expectedSize, 42)
        XCTAssertTrue(parsed.overwrite)
        XCTAssertFalse(parsed.background)

        for arguments: [String: Value] in [
            ["path": "Shared/a.zip"],
            ["url": "https://example.com/a.zip"],
            ["url": "http://example.com/a.zip", "path": "Shared/a.zip"],
            ["url": "https://example.com/a.zip", "path": "Shared/a.zip", "expectedSize": 1_073_741_825],
            ["url": "https://example.com/a.zip", "path": "Shared/a.zip", "expectedSHA256": "abc"],
        ] {
            XCTAssertThrowsError(try FilesDownload.parse(arguments), "\(arguments)") {
                XCTAssertNotNil($0 as? FilesError, "\($0)")
            }
        }
    }

    func testDownloadIsAWriteThatFollowsTheSetting() async throws {
        let tools = FilesTools.writeTools(provider: NoFolders(), isEnabled: { false })
        let download = try XCTUnwrap(tools.first { $0.name == "files_download" })
        XCTAssertEqual(download.annotations.readOnlyHint, false)
        XCTAssertTrue(FilesTools.writeToolNames.contains("files_download"))
        XCTAssertEqual(AppWidget.kind(forTool: "files_download"), "done:File Downloaded")
        do {
            _ = try await download(["url": "https://example.com/a.zip", "path": "Shared/a.zip"])
            XCTFail("a download ran with changes off")
        } catch {
            XCTAssertEqual(error as? WritesDisabledError, WritesDisabledError(tool: "files_download"))
        }
    }

    private struct NoFolders: FilesRootProviding {
        func statuses() -> [FilesRootStatus] { [] }
        func withAccess<T>(_ body: (FilesAccess) throws -> T) throws -> T { try body(FilesAccess(roots: [])) }
    }
}
