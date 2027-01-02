import CryptoKit
import Foundation
import Network
import Security

/// Why a download was refused or stopped, in words that a client can act on.
enum FilesDownloadError: ClientReadableError, Equatable {
    case invalidURL(String)
    case insecureRedirect(String)
    case privateHost(String)
    case httpStatus(Int)
    case tooLarge(Int64)
    case sizeMismatch(expected: Int64, actual: Int64)
    case hashMismatch(expected: String, actual: String)
    case unexpectedRange(String)
    case rangeNotSatisfiable
    case notEnoughSpace(needed: Int64, available: Int64)
    case network(String)
    case disk(String)

    var errorDescription: String? {
        let format = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        switch self {
        case .invalidURL(let reason):
            return "Invalid url: \(reason)"
        case .insecureRedirect(let url):
            return "The server redirected to \(url), which isn't https, so iMCP+ stopped. Nothing was saved."
        case .privateHost(let host):
            return
                "\(host) is on this Mac or a private network, which a client on another device can't download from. Nothing was saved."
        case .httpStatus(let code):
            return
                "The server answered HTTP \(code) (\(HTTPURLResponse.localizedString(forStatusCode: code))). Nothing was saved."
        case .tooLarge(let size):
            return
                "The file is \(size) bytes or more, over the \(FilesDownloadRules.maximumBytes) bytes (1 GiB) that files_download takes. Nothing was saved."
        case .sizeMismatch(let expected, let actual):
            return
                "The file is \(actual) bytes, not the \(expected) bytes that expectedSize says. The download was discarded."
        case .hashMismatch(let expected, let actual):
            return
                "The file's SHA-256 is \(actual), not \(expected). The download was discarded and nothing was saved."
        case .unexpectedRange(let detail):
            return "The server sent a part of the file other than the one asked for (\(detail)). Try again."
        case .rangeNotSatisfiable:
            return "The server refused to resume the download (HTTP 416)."
        case .notEnoughSpace(let needed, let available):
            return
                "There isn't room for the download: it needs \(format(needed)), including a safety margin of 1 GB or 5 percent of the volume, and the volume has \(format(available)) free. Nothing was saved."
        case .network(let message):
            return
                "The download stopped: \(message). What arrived is kept, so calling files_download again with the same url and path resumes it."
        case .disk(let message):
            return "The download couldn't be written: \(message)."
        }
    }
}

/// The rules a download follows, kept free of I/O so tests can check them.
enum FilesDownloadRules {
    /// The largest file that files_download takes: 1 GiB.
    static let maximumBytes: Int64 = 1_073_741_824
    /// The extended attribute on a `.part` file that holds the server's validator (ETag or Last-Modified),
    /// so a resume asks only for the rest of the same version of the file.
    static let validatorAttribute = "me.mattt.iMCP.download.validator"

    /// The URL to download, which must be https with a host.
    /// - Parameter allowLoopbackHTTP: Lets tests and benchmarks use plain http on 127.0.0.1 or localhost.
    ///   The tool never sets it.
    static func validatedURL(_ text: String, allowLoopbackHTTP: Bool = false) throws -> URL {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed), let url = components.url else {
            throw FilesDownloadError.invalidURL("\"\(text)\" isn't a URL")
        }
        guard let host = components.host, !host.isEmpty else {
            throw FilesDownloadError.invalidURL("\"\(text)\" has no host")
        }
        guard isAllowed(url, allowLoopbackHTTP: allowLoopbackHTTP) else {
            throw FilesDownloadError.invalidURL("only https URLs are downloaded, not \"\(components.scheme ?? "")\"")
        }
        return url
    }

    /// Whether a URL, first or after a redirect, may be fetched.
    static func isAllowed(_ url: URL?, allowLoopbackHTTP: Bool = false) -> Bool {
        guard let url, let scheme = url.scheme?.lowercased(), let host = url.host, !host.isEmpty else { return false }
        if scheme == "https" { return true }
        return allowLoopbackHTTP && scheme == "http" && ["127.0.0.1", "localhost", "::1"].contains(host.lowercased())
    }

    /// Resolves a URL's host once, checks that it is a public name and every resolved address is public,
    /// and returns the validated host and raw address bytes (4 for IPv4, 16 for IPv6) so the caller can
    /// connect directly to a validated IP without a second DNS lookup.
    static func resolvePublicHost(
        _ url: URL,
        resolve: ClientMetadataFetcher.Resolver = { try await ClientMetadataFetcher.resolveAddresses($0) }
    ) async throws -> (host: String, addresses: [[UInt8]]) {
        guard let host = url.host(), ClientMetadataFetcher.isPublicName(host) else {
            throw FilesDownloadError.privateHost(url.host() ?? "")
        }
        let addresses: [[UInt8]]
        do { addresses = try await resolve(host) } catch {
            throw FilesDownloadError.network("\(host) couldn't be found")
        }
        guard !addresses.isEmpty, addresses.allSatisfy(ClientMetadataFetcher.isPublic(bytes:)) else {
            throw FilesDownloadError.privateHost(host)
        }
        return (host, addresses)
    }

    /// Throws unless a URL's host is a public name whose every address is public.
    static func requirePublicHost(
        _ url: URL,
        resolve: ClientMetadataFetcher.Resolver = { try await ClientMetadataFetcher.resolveAddresses($0) }
    ) async throws {
        _ = try await resolvePublicHost(url, resolve: resolve)
    }

    /// Percent-encoded request target (`path` + optional `?query`), checked against control characters
    /// so a URL cannot inject HTTP headers into a raw HTTP/1.1 request.
    static func requestTarget(for url: URL) throws -> String {
        let path = url.path(percentEncoded: true)
        var target = path.isEmpty ? "/" : path
        if let query = url.query(percentEncoded: true) { target += "?" + query }
        guard target.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7F }) else {
            throw FilesDownloadError.invalidURL("the URL contains invalid characters")
        }
        return target
    }

    /// How many bytes a file has when the server sends the rest of it from `start`, or nil if it doesn't say.
    static func total(rangeTotal: Int64?, start: Int64, length: Int64?) throws -> Int64? {
        if let rangeTotal { return rangeTotal }
        guard let length else { return nil }
        let (sum, overflow) = start.addingReportingOverflow(length)
        guard !overflow else { throw FilesDownloadError.tooLarge(.max) }
        return sum
    }

    /// A SHA-256 as 64 hex digits, lowercased, or nil if none was given.
    static func validatedSHA256(_ text: String?) throws -> String? {
        guard let text, !text.isEmpty else { return nil }
        let hex = text.lowercased()
        guard hex.count == 64, hex.allSatisfy({ $0.isHexDigit }) else {
            throw FilesDownloadArgumentError("expectedSHA256 must be 64 hexadecimal digits")
        }
        return hex
    }

    /// An expected size in bytes, which must be 0 through the cap.
    static func validatedExpectedSize(_ size: Int?) throws -> Int64? {
        guard let size else { return nil }
        guard size >= 0 else { throw FilesDownloadArgumentError("expectedSize can't be negative") }
        guard Int64(size) <= maximumBytes else { throw FilesDownloadError.tooLarge(Int64(size)) }
        return Int64(size)
    }

    /// The Range header that asks for the rest of a file after `offset` bytes, or nil to ask for all of it.
    static func rangeHeader(resumingFrom offset: Int64) -> String? {
        offset > 0 ? "bytes=\(offset)-" : nil
    }

    /// Whether `value` is safe to interpolate into an HTTP/1.1 header line (no CR, LF, or control characters).
    static func isValidHeaderValue(_ value: String) -> Bool {
        !value.isEmpty
            && value.unicodeScalars.allSatisfy { scalar in
                scalar.value == 0x09 || (scalar.value >= 0x20 && scalar.value != 0x7F)
            }
    }

    /// The If-Range header for a stored validator. A weak ETag or control-bearing value can't be used there.
    static func ifRangeHeader(validator: String?) -> String? {
        guard let validator, isValidHeaderValue(validator), !validator.hasPrefix("W/") else { return nil }
        return validator
    }

    /// The validator a response offers for a later resume: its strong ETag, else its Last-Modified date.
    static func validator(etag: String?, lastModified: String?) -> String? {
        if let etag, isValidHeaderValue(etag), !etag.hasPrefix("W/") { return etag }
        if let lastModified, isValidHeaderValue(lastModified) { return lastModified }
        return nil
    }

    /// A Content-Range header, "bytes start-end/total" or "bytes */total", as numbers.
    static func parseContentRange(_ header: String) -> (start: Int64?, end: Int64?, total: Int64?)? {
        let text = header.trimmingCharacters(in: .whitespaces)
        guard text.lowercased().hasPrefix("bytes ") else { return nil }
        let parts = text.dropFirst(6).split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        let total = parts[1] == "*" ? nil : Int64(parts[1])
        if parts[1] != "*", total == nil { return nil }
        if parts[0] == "*" { return (nil, nil, total) }
        let bounds = parts[0].split(separator: "-", maxSplits: 1).compactMap { Int64($0) }
        guard bounds.count == 2, bounds[0] <= bounds[1] else { return nil }
        return (bounds[0], bounds[1], total)
    }

    /// Throws if a file of `total` bytes can't be taken: over the cap, or not the size the client expects.
    static func checkTotal(_ total: Int64, expectedSize: Int64?, maximum: Int64 = maximumBytes) throws {
        guard total <= maximum else { throw FilesDownloadError.tooLarge(total) }
        if let expectedSize, total != expectedSize {
            throw FilesDownloadError.sizeMismatch(expected: expectedSize, actual: total)
        }
    }

    /// Throws unless the finished file has the size and SHA-256 the client expects.
    static func verify(size: Int64, sha256: String, expectedSize: Int64?, expectedSHA256: String?) throws {
        if let expectedSize, size != expectedSize {
            throw FilesDownloadError.sizeMismatch(expected: expectedSize, actual: size)
        }
        if let expectedSHA256, sha256 != expectedSHA256.lowercased() {
            throw FilesDownloadError.hashMismatch(expected: expectedSHA256.lowercased(), actual: sha256)
        }
    }

    /// The hidden name of the partial file next to the destination, the same for the same url and path,
    /// so a later call finds it and resumes. It starts with ".imcp-", like the other temporary files of a write.
    static func partName(url: URL, destination: String) -> String {
        let digest = SHA256.hash(data: Data((url.absoluteString + "\n" + destination).utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return ".imcp-download-\(hex).part"
    }
}

/// An invalid argument to the download tool.
struct FilesDownloadArgumentError: ClientReadableError, Equatable {
    var message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// How far a download has come, read by the job's status while the transfer writes it.
final class FilesDownloadProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var _received: Int64 = 0
    private var _total: Int64?
    private var _resumedFrom: Int64 = 0

    var received: Int64 { lock.withLock { _received } }
    var total: Int64? { lock.withLock { _total } }
    var resumedFrom: Int64 { lock.withLock { _resumedFrom } }

    func set(received: Int64? = nil, total: Int64?? = nil, resumedFrom: Int64? = nil) {
        lock.withLock {
            if let received { _received = received }
            if let total { _total = total }
            if let resumedFrom { _resumedFrom = resumedFrom }
        }
    }
}

/// Streams one URL into an open file, hashing as it writes, so no more than one network chunk is in memory.
///
/// The file is written at explicit offsets through its descriptor. A resume starts at `offset` with a Range request;
/// a server that sends the whole file instead (200) starts it over from byte 0.
/// Redirects to anything but https are refused, and the file stops at the cap, whatever Content-Length says.
final class FilesDownloadTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Request: Sendable {
        var url: URL
        /// The bytes already in the file, all of which `hasher` has seen.
        var offset: Int64 = 0
        /// The validator stored with those bytes, sent as If-Range.
        var validator: String?
        var expectedSize: Int64?
        var maximumBytes: Int64 = FilesDownloadRules.maximumBytes
        var allowLoopbackHTTP = false
        /// Refuses hosts on this Mac and private networks, for a client on another device.
        /// Connects directly to the validated IP over NWConnection + TLS SNI so DNS cannot rebind between checks.
        var publicHostsOnly = false
        var idleTimeout: TimeInterval = 60
        /// Optional resolver override for unit tests; production uses `ClientMetadataFetcher.resolveAddresses`.
        var resolver: ClientMetadataFetcher.Resolver? = nil
        /// Lets unit tests exercise the pinned-IP NWConnection transport against a local plaintext TCP listener.
        var pinnedPlaintextForTests = false
    }

    struct Outcome: Sendable {
        /// The size of the whole file.
        var size: Int64
        var sha256: String
        /// The byte this transfer started at: 0 for a fresh download.
        var resumedFrom: Int64
        /// The bytes that came over the network in this transfer.
        var received: Int64
        /// The validator of the version downloaded, for a later resume.
        var validator: String?
    }

    private let request: Request
    private let descriptor: Int32
    private var hasher: SHA256
    private let progress: FilesDownloadProgress?
    /// Called once the size is known, before any byte is written: throw to refuse (no room, for example).
    private let willWrite: (_ remaining: Int64?, _ validator: String?) throws -> Void

    private var position: Int64
    private var resumedFrom: Int64
    private var received: Int64 = 0
    private var validator: String?
    /// The size of the whole file, when a server that sends only the rest of it says so.
    private var resumedTotal: Int64?
    private var failure: Error?
    private var continuation: CheckedContinuation<Outcome, Error>?

    init(
        _ request: Request,
        descriptor: Int32,
        hasher: SHA256,
        progress: FilesDownloadProgress? = nil,
        willWrite: @escaping (_ remaining: Int64?, _ validator: String?) throws -> Void = { _, _ in }
    ) {
        self.request = request
        self.descriptor = descriptor
        self.hasher = hasher
        self.progress = progress
        self.willWrite = willWrite
        self.position = request.offset
        self.resumedFrom = request.offset
        self.validator = request.validator
    }

    func run() async throws -> Outcome {
        if request.publicHostsOnly || request.pinnedPlaintextForTests {
            return try await runPinned()
        }
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "iMCP files_download"
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = request.idleTimeout
        configuration.timeoutIntervalForResource = 6 * 3600
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        defer { session.finishTasksAndInvalidate() }

        var urlRequest = URLRequest(url: request.url)
        applyHeaders(to: &urlRequest)
        let task = session.dataTask(with: urlRequest)
        progress?.set(received: request.offset, resumedFrom: request.offset)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.addOperation {
                    self.continuation = continuation
                    task.resume()
                }
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func applyHeaders(to urlRequest: inout URLRequest) {
        // The bytes as stored, so sizes, ranges and the hash are the file's and not a compressed form's.
        urlRequest.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let range = FilesDownloadRules.rangeHeader(resumingFrom: request.offset) {
            urlRequest.setValue(range, forHTTPHeaderField: "Range")
            if let ifRange = FilesDownloadRules.ifRangeHeader(validator: request.validator) {
                urlRequest.setValue(ifRange, forHTTPHeaderField: "If-Range")
            }
        }
    }

    private func fail(_ error: Error, _ task: URLSessionTask) {
        if failure == nil { failure = error }
        task.cancel()
    }

    /// Shared HTTP response validation and file state reset used by both `URLSession` and pinned-IP transfers.
    /// Returns `true` when body bytes should be streamed, or `false` when HTTP 416 proves the file is already complete.
    private func applyResponse(
        statusCode: Int,
        expectedContentLength: Int64?,
        header: (String) -> String?
    ) throws -> Bool {
        var total: Int64?
        switch statusCode {
        case 206 where request.offset > 0:
            guard let rangeHeader = header("Content-Range"),
                let range = FilesDownloadRules.parseContentRange(rangeHeader), let start = range.start
            else { throw FilesDownloadError.unexpectedRange("no usable Content-Range") }
            guard start == request.offset else {
                throw FilesDownloadError.unexpectedRange("it starts at byte \(start), not \(request.offset)")
            }
            total = try FilesDownloadRules.total(rangeTotal: range.total, start: start, length: expectedContentLength)
            resumedTotal = total
        case 200:
            if position > 0 {
                // The server sent the whole file: start it over.
                guard ftruncate(descriptor, 0) == 0 else {
                    throw FilesDownloadError.disk(String(cString: strerror(errno)))
                }
                position = 0
                resumedFrom = 0
                hasher = SHA256()
                progress?.set(received: 0, resumedFrom: 0)
            }
            total = expectedContentLength
        case 416 where request.offset > 0:
            // Asked for bytes past the end: the file may already be complete.
            let range = header("Content-Range").flatMap(FilesDownloadRules.parseContentRange)
            guard range?.total == request.offset else { throw FilesDownloadError.rangeNotSatisfiable }
            total = request.offset
        default:
            throw FilesDownloadError.httpStatus(statusCode)
        }
        if let total {
            try FilesDownloadRules.checkTotal(
                total,
                expectedSize: request.expectedSize,
                maximum: request.maximumBytes
            )
            progress?.set(total: .some(total))
        }
        validator =
            FilesDownloadRules.validator(etag: header("ETag"), lastModified: header("Last-Modified"))
            ?? (statusCode == 206 ? request.validator : nil)
        if statusCode == 416 { return false }
        try willWrite(total.map { $0 - position }, validator)
        return true
    }

    private func writeBodyChunk(_ data: Data) throws {
        guard !data.isEmpty else { return }
        let limit = request.expectedSize.map { min($0, request.maximumBytes) } ?? request.maximumBytes
        guard position + Int64(data.count) <= limit else {
            let error: FilesDownloadError =
                position + Int64(data.count) > request.maximumBytes
                ? .tooLarge(position + Int64(data.count))
                : .sizeMismatch(expected: limit, actual: position + Int64(data.count))
            throw error
        }
        try data.withUnsafeBytes { buffer in
            var written = 0
            while written < buffer.count {
                let count = pwrite(
                    descriptor,
                    buffer.baseAddress! + written,
                    buffer.count - written,
                    off_t(position) + off_t(written)
                )
                if count < 0 {
                    if errno == EINTR { continue }
                    throw FilesDownloadError.disk(String(cString: strerror(errno)))
                }
                written += count
            }
        }
        hasher.update(data: data)
        position += Int64(data.count)
        received += Int64(data.count)
        progress?.set(received: position)
    }

    private func finalizeOutcome() throws -> Outcome {
        if let resumedTotal, position != resumedTotal {
            throw FilesDownloadError.network("the server sent \(position) of \(resumedTotal) bytes")
        }
        fsync(descriptor)
        return Outcome(
            size: position,
            sha256: hasher.finalize().map { String(format: "%02x", $0) }.joined(),
            resumedFrom: resumedFrom,
            received: received,
            validator: validator
        )
    }

    // MARK: - Pinned-IP NWConnection transport (closes DNS-rebinding window)

    private static let maximumPinnedRedirects = 10
    private static let maximumPinnedHeaderBytes = 64 * 1024

    private func runPinned() async throws -> Outcome {
        progress?.set(received: request.offset, resumedFrom: request.offset)
        let resolver = request.resolver ?? { try await ClientMetadataFetcher.resolveAddresses($0) }
        var currentURL = request.url

        for _ in 0 ... Self.maximumPinnedRedirects {
            try Task.checkCancellation()
            guard
                FilesDownloadRules.isAllowed(currentURL, allowLoopbackHTTP: request.allowLoopbackHTTP)
                    || (request.pinnedPlaintextForTests && currentURL.scheme?.lowercased() == "http")
            else {
                throw FilesDownloadError.insecureRedirect(currentURL.absoluteString)
            }
            let useTLS = currentURL.scheme?.lowercased() == "https"
            let host: String
            let addresses: [[UInt8]]
            if request.publicHostsOnly {
                (host, addresses) = try await FilesDownloadRules.resolvePublicHost(currentURL, resolve: resolver)
            } else {
                guard let resolvedHost = currentURL.host(), !resolvedHost.isEmpty,
                    FilesDownloadRules.isValidHeaderValue(resolvedHost)
                else {
                    throw FilesDownloadError.invalidURL("\"\(currentURL.absoluteString)\" has no valid host")
                }
                host = resolvedHost
                do { addresses = try await resolver(host) } catch {
                    throw FilesDownloadError.network("\(host) couldn't be found")
                }
                guard !addresses.isEmpty else { throw FilesDownloadError.network("\(host) couldn't be found") }
            }

            let defaultPort = useTLS ? 443 : 80
            let portNumber = currentURL.port ?? defaultPort
            guard portNumber > 0, portNumber <= 65535, let nwPort = NWEndpoint.Port(rawValue: UInt16(portNumber)) else {
                throw FilesDownloadError.invalidURL("invalid port in \"\(currentURL.absoluteString)\"")
            }
            let target = try FilesDownloadRules.requestTarget(for: currentURL)
            let hostHeader: String = {
                let bracketed = host.contains(":") ? "[\(host)]" : host
                return portNumber == defaultPort ? bracketed : "\(bracketed):\(portNumber)"
            }()
            var headerLines = [
                "GET \(target) HTTP/1.1",
                "Host: \(hostHeader)",
                "Accept-Encoding: identity",
                "Connection: close",
            ]
            if let range = FilesDownloadRules.rangeHeader(resumingFrom: request.offset) {
                headerLines.append("Range: \(range)")
                if let ifRange = FilesDownloadRules.ifRangeHeader(validator: request.validator) {
                    headerLines.append("If-Range: \(ifRange)")
                }
            }
            let requestBytes = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)

            let stream = try await FilesDownloadPinnedStream.connect(
                host: host,
                addresses: addresses,
                port: nwPort,
                useTLS: useTLS,
                idleTimeout: request.idleTimeout
            )
            defer { stream.close() }

            try await stream.send(requestBytes)
            let (statusCode, headers, initialBody) = try await readPinnedResponseHead(from: stream)

            if [301, 302, 303, 307, 308].contains(statusCode), let location = headers["location"], !location.isEmpty {
                guard let nextURL = URL(string: location, relativeTo: currentURL)?.absoluteURL else {
                    throw FilesDownloadError.insecureRedirect(location)
                }
                guard
                    FilesDownloadRules.isAllowed(nextURL, allowLoopbackHTTP: request.allowLoopbackHTTP)
                        || (request.pinnedPlaintextForTests && nextURL.scheme?.lowercased() == "http")
                else {
                    throw FilesDownloadError.insecureRedirect(nextURL.absoluteString)
                }
                currentURL = nextURL
                continue
            }

            let isChunked =
                headers["transfer-encoding"]?.lowercased()
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .contains("chunked") ?? false
            let contentLength: Int64?
            if isChunked {
                contentLength = nil
            } else if let rawLength = headers["content-length"] {
                let parts = rawLength.split(separator: ",", omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                var parsed: Int64?
                for part in parts {
                    guard !part.isEmpty,
                        part.utf8.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }),
                        let value = Int64(part)
                    else {
                        throw FilesDownloadError.network("the server sent an invalid Content-Length")
                    }
                    if let existing = parsed, existing != value {
                        throw FilesDownloadError.network("the server sent conflicting Content-Length headers")
                    }
                    parsed = value
                }
                contentLength = parsed
            } else {
                contentLength = nil
            }
            let shouldReadBody = try applyResponse(
                statusCode: statusCode,
                expectedContentLength: contentLength,
                header: { headers[$0.lowercased()] }
            )
            if !shouldReadBody {
                return try finalizeOutcome()
            }

            if isChunked {
                var decoder = FilesDownloadChunkedDecoder()
                if !initialBody.isEmpty {
                    try decoder.feed(initialBody) { try writeBodyChunk($0) }
                }
                while !decoder.isDone {
                    guard let chunk = try await stream.receive() else {
                        throw FilesDownloadError.network("the server closed the connection before the file finished")
                    }
                    try decoder.feed(chunk) { try writeBodyChunk($0) }
                }
            } else if let contentLength {
                var remaining = contentLength
                if !initialBody.isEmpty {
                    let take = min(Int64(initialBody.count), remaining)
                    if take > 0 {
                        try writeBodyChunk(Data(initialBody.prefix(Int(take))))
                        remaining -= take
                    }
                }
                while remaining > 0 {
                    guard let chunk = try await stream.receive() else {
                        throw FilesDownloadError.network("the server closed the connection before the file finished")
                    }
                    let take = min(Int64(chunk.count), remaining)
                    if take > 0 {
                        try writeBodyChunk(Data(chunk.prefix(Int(take))))
                        remaining -= take
                    }
                }
            } else {
                if !initialBody.isEmpty { try writeBodyChunk(initialBody) }
                while let chunk = try await stream.receive() {
                    try writeBodyChunk(chunk)
                }
            }

            return try finalizeOutcome()
        }
        throw FilesDownloadError.network("too many redirects")
    }

    private func readPinnedResponseHead(
        from stream: FilesDownloadPinnedStream
    ) async throws -> (statusCode: Int, headers: [String: String], remainder: Data) {
        let separator = Data("\r\n\r\n".utf8)
        var buffer = Data()
        var scanFrom = 0
        var interimCount = 0
        while true {
            let searchStart = max(0, scanFrom - 3)
            if let range = buffer.range(of: separator, in: searchStart ..< buffer.count) {
                let headData = buffer[..<range.lowerBound]
                let remainder = Data(buffer[range.upperBound...])
                guard let headText = String(data: headData, encoding: .utf8) else {
                    throw FilesDownloadError.network("the server's answer isn't HTTP")
                }
                let lines = headText.components(separatedBy: "\r\n")
                guard let statusLine = lines.first else {
                    throw FilesDownloadError.network("the server's answer isn't HTTP")
                }
                let parts = statusLine.split(separator: " ")
                guard parts.count >= 2, parts[0].hasPrefix("HTTP/1."), let statusCode = Int(parts[1]) else {
                    throw FilesDownloadError.network("the server's answer isn't HTTP")
                }
                // Skip 1xx interim responses (e.g. 100 Continue, 103 Early Hints) per RFC 9110 §15.2.
                if (100 ... 199).contains(statusCode) {
                    interimCount += 1
                    guard interimCount <= 10 else {
                        throw FilesDownloadError.network("the server sent too many interim responses")
                    }
                    buffer = remainder
                    scanFrom = 0
                    continue
                }
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    guard let colon = line.firstIndex(of: ":") else { continue }
                    let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    if let existing = headers[key] {
                        headers[key] = existing + ", " + value
                    } else {
                        headers[key] = value
                    }
                }
                return (statusCode, headers, remainder)
            }
            if buffer.count >= Self.maximumPinnedHeaderBytes {
                throw FilesDownloadError.network("the server's response headers were too large")
            }
            scanFrom = buffer.count
            guard let chunk = try await stream.receive() else {
                throw FilesDownloadError.network("the server closed the connection before sending a response")
            }
            buffer.append(chunk)
        }
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard FilesDownloadRules.isAllowed(newRequest.url, allowLoopbackHTTP: request.allowLoopbackHTTP) else {
            fail(FilesDownloadError.insecureRedirect(newRequest.url?.absoluteString ?? "an invalid URL"), task)
            completionHandler(nil)
            return
        }
        var next = newRequest
        applyHeaders(to: &next)
        completionHandler(next)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        do {
            guard let http = response as? HTTPURLResponse else {
                throw FilesDownloadError.network("the server's answer isn't HTTP")
            }
            let length = http.expectedContentLength >= 0 ? http.expectedContentLength : nil
            let shouldReadBody = try applyResponse(
                statusCode: http.statusCode,
                expectedContentLength: length,
                header: { http.value(forHTTPHeaderField: $0) }
            )
            if !shouldReadBody {
                completionHandler(.cancel)
                finish(task: dataTask, error: nil)
                return
            }
            completionHandler(.allow)
        } catch {
            if failure == nil { failure = error }
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        do {
            try writeBodyChunk(data)
        } catch {
            fail(error, dataTask)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(task: task, error: error)
    }

    private func finish(task: URLSessionTask, error: Error?) {
        guard let continuation else { return }
        self.continuation = nil
        if let failure {
            continuation.resume(throwing: failure)
            return
        }
        if let error {
            if (error as? URLError)?.code == .cancelled {
                continuation.resume(throwing: CancellationError())
            } else {
                continuation.resume(throwing: FilesDownloadError.network(error.localizedDescription))
            }
            return
        }
        do {
            continuation.resume(returning: try finalizeOutcome())
        } catch {
            continuation.resume(throwing: error)
        }
    }

    // MARK: - Partial files

    /// A hasher that has seen the first `length` bytes of the file, read in pieces so memory stays small.
    static func hasher(over descriptor: Int32, length: Int64, chunk: Int = 1_048_576) throws -> SHA256 {
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: chunk)
        var offset: Int64 = 0
        while offset < length {
            let want = Int(min(Int64(chunk), length - offset))
            let count = buffer.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress!, want, off_t(offset)) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw FilesDownloadError.disk(String(cString: strerror(errno))) }
            buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<count])) }
            offset += Int64(count)
        }
        return hasher
    }

    /// The validator stored on a partial file, or nil.
    static func storedValidator(_ descriptor: Int32) -> String? {
        var buffer = [UInt8](repeating: 0, count: 1024)
        let count = fgetxattr(descriptor, FilesDownloadRules.validatorAttribute, &buffer, buffer.count, 0, 0)
        guard count > 0 else { return nil }
        return String(decoding: buffer[..<count], as: UTF8.self)
    }

    /// Stores (or with nil, removes) the validator on a partial file.
    static func storeValidator(_ validator: String?, on descriptor: Int32) {
        guard let validator else {
            fremovexattr(descriptor, FilesDownloadRules.validatorAttribute, 0)
            return
        }
        let bytes = Array(validator.utf8.prefix(1024))
        fsetxattr(descriptor, FilesDownloadRules.validatorAttribute, bytes, bytes.count, 0, 0)
    }
}

/// One TCP/TLS connection pinned directly to a validated IP address (never re-resolving DNS),
/// with TLS SNI and system certificate verification bound to the original hostname.
final class FilesDownloadPinnedStream: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let idleTimeout: TimeInterval

    private init(connection: NWConnection, queue: DispatchQueue, idleTimeout: TimeInterval) {
        self.connection = connection
        self.queue = queue
        self.idleTimeout = idleTimeout
    }

    static func connect(
        host: String,
        addresses: [[UInt8]],
        port: NWEndpoint.Port,
        useTLS: Bool,
        idleTimeout: TimeInterval
    ) async throws -> FilesDownloadPinnedStream {
        var lastError: Error = FilesDownloadError.network("\(host) couldn't be reached")
        for address in addresses {
            try Task.checkCancellation()
            guard let endpointHost = Self.endpointHost(for: address) else { continue }
            do {
                return try await connectOne(
                    host: host,
                    endpointHost: endpointHost,
                    port: port,
                    useTLS: useTLS,
                    idleTimeout: idleTimeout
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private static func endpointHost(for address: [UInt8]) -> NWEndpoint.Host? {
        switch address.count {
        case 4: IPv4Address(Data(address)).map { .ipv4($0) }
        case 16: IPv6Address(Data(address)).map { .ipv6($0) }
        default: nil
        }
    }

    private static func connectOne(
        host: String,
        endpointHost: NWEndpoint.Host,
        port: NWEndpoint.Port,
        useTLS: Bool,
        idleTimeout: TimeInterval
    ) async throws -> FilesDownloadPinnedStream {
        let parameters: NWParameters
        if useTLS {
            let tls = NWProtocolTLS.Options()
            // Bind TLS SNI and certificate hostname verification to the original hostname, not the pinned IP.
            sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, host)
            sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
            parameters = NWParameters(tls: tls)
        } else {
            parameters = NWParameters.tcp
        }
        let connection = NWConnection(host: endpointHost, port: port, using: parameters)
        let queue = DispatchQueue(label: "iMCP.files_download.pinned")

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let once = OnceContinuation(continuation)
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + max(idleTimeout, 1))
                timer.setEventHandler {
                    if once.finish(.failure(FilesDownloadError.network("timed out connecting to \(host)"))) {
                        connection.cancel()
                    }
                }
                timer.resume()
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        timer.cancel()
                        connection.stateUpdateHandler = nil
                        once.finish(.success(()))
                    case .failed(let error):
                        timer.cancel()
                        connection.stateUpdateHandler = nil
                        connection.cancel()
                        once.finish(.failure(FilesDownloadError.network(error.localizedDescription)))
                    case .waiting(let error):
                        timer.cancel()
                        connection.stateUpdateHandler = nil
                        connection.cancel()
                        once.finish(.failure(FilesDownloadError.network(error.localizedDescription)))
                    case .cancelled:
                        timer.cancel()
                        connection.stateUpdateHandler = nil
                        once.finish(.failure(CancellationError()))
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
            }
        } onCancel: {
            connection.cancel()
        }
        return FilesDownloadPinnedStream(connection: connection, queue: queue, idleTimeout: idleTimeout)
    }

    func send(_ data: Data) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let once = OnceContinuation(continuation)
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + max(idleTimeout, 1))
                timer.setEventHandler {
                    if once.finish(.failure(FilesDownloadError.network("timed out sending request"))) {
                        self.connection.cancel()
                    }
                }
                timer.resume()
                connection.send(
                    content: data,
                    completion: .contentProcessed { error in
                        timer.cancel()
                        if let error {
                            if case .posix(.ECANCELED) = error {
                                once.finish(.failure(CancellationError()))
                            } else {
                                once.finish(.failure(FilesDownloadError.network(error.localizedDescription)))
                            }
                        } else {
                            once.finish(.success(()))
                        }
                    }
                )
            }
        } onCancel: {
            connection.cancel()
        }
    }

    func receive(maximumLength: Int = 65_536) async throws -> Data? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, Error>) in
                let once = OnceContinuation(continuation)
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + max(idleTimeout, 1))
                timer.setEventHandler {
                    if once.finish(.failure(FilesDownloadError.network("timed out waiting for data"))) {
                        self.connection.cancel()
                    }
                }
                timer.resume()
                connection.receive(minimumIncompleteLength: 1, maximumLength: maximumLength) {
                    content,
                    _,
                    isComplete,
                    error in
                    timer.cancel()
                    if let content, !content.isEmpty {
                        once.finish(.success(content))
                        return
                    }
                    if isComplete {
                        once.finish(.success(nil))
                        return
                    }
                    if let error {
                        if case .posix(.ECANCELED) = error {
                            once.finish(.failure(CancellationError()))
                        } else {
                            once.finish(.failure(FilesDownloadError.network(error.localizedDescription)))
                        }
                        return
                    }
                    once.finish(.success(nil))
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }

    func close() {
        connection.cancel()
    }

    private final class OnceContinuation<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?

        init(_ continuation: CheckedContinuation<T, Error>) { self.continuation = continuation }

        @discardableResult
        func finish(_ result: Result<T, Error>) -> Bool {
            let pending = lock.withLock { () -> CheckedContinuation<T, Error>? in
                defer { continuation = nil }
                return continuation
            }
            pending?.resume(with: result)
            return pending != nil
        }
    }
}

/// Incremental HTTP/1.1 `Transfer-Encoding: chunked` decoder that streams slices without buffering the full body.
struct FilesDownloadChunkedDecoder {
    private enum State {
        case sizeLine
        case chunkData(remaining: Int)
        case chunkCRLF
        case trailers
        case done
    }

    private static let maxSizeLineBytes = 4096
    private static let maxTrailerBytes = 16 * 1024

    private var state: State = .sizeLine
    private var buffer = Data()
    private var consumedTrailers = 0

    var isDone: Bool {
        if case .done = state { return true }
        return false
    }

    mutating func feed(_ input: Data, emit: (Data) throws -> Void) throws {
        if !input.isEmpty { buffer.append(input) }
        let crlf = Data("\r\n".utf8)
        while true {
            switch state {
            case .done:
                return
            case .sizeLine:
                guard let end = buffer.range(of: crlf) else {
                    if buffer.count > Self.maxSizeLineBytes {
                        throw FilesDownloadError.network("the server sent an invalid chunk header")
                    }
                    return
                }
                let lineData = buffer[..<end.lowerBound]
                guard lineData.count <= Self.maxSizeLineBytes else {
                    throw FilesDownloadError.network("the server sent an invalid chunk header")
                }
                buffer = Data(buffer[end.upperBound...])
                guard let line = String(data: lineData, encoding: .utf8) else {
                    throw FilesDownloadError.network("the server sent an invalid chunk header")
                }
                let hexPart =
                    line.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first?
                    .trimmingCharacters(in: .whitespaces) ?? ""
                guard !hexPart.isEmpty,
                    hexPart.utf8.allSatisfy({
                        ($0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9"))
                            || ($0 >= UInt8(ascii: "a") && $0 <= UInt8(ascii: "f"))
                            || ($0 >= UInt8(ascii: "A") && $0 <= UInt8(ascii: "F"))
                    }),
                    let chunkSize = Int(hexPart, radix: 16), chunkSize >= 0
                else {
                    throw FilesDownloadError.network("the server sent an invalid chunk size")
                }
                state = chunkSize == 0 ? .trailers : .chunkData(remaining: chunkSize)
            case .chunkData(let remaining):
                guard !buffer.isEmpty else { return }
                let take = min(remaining, buffer.count)
                let slice = Data(buffer.prefix(take))
                buffer = Data(buffer.dropFirst(take))
                try emit(slice)
                if take == remaining {
                    state = .chunkCRLF
                } else {
                    state = .chunkData(remaining: remaining - take)
                    return
                }
            case .chunkCRLF:
                guard buffer.count >= 2 else { return }
                guard buffer[buffer.startIndex] == 0x0D,
                    buffer[buffer.index(after: buffer.startIndex)] == 0x0A
                else {
                    throw FilesDownloadError.network("the server sent malformed chunk framing")
                }
                buffer = Data(buffer.dropFirst(2))
                state = .sizeLine
            case .trailers:
                guard let end = buffer.range(of: crlf) else {
                    if consumedTrailers + buffer.count > Self.maxTrailerBytes {
                        throw FilesDownloadError.network("the server's chunk trailers were too large")
                    }
                    return
                }
                let lineLength = buffer.distance(from: buffer.startIndex, to: end.lowerBound)
                consumedTrailers += lineLength + 2
                if consumedTrailers > Self.maxTrailerBytes {
                    throw FilesDownloadError.network("the server's chunk trailers were too large")
                }
                buffer = Data(buffer[end.upperBound...])
                if lineLength == 0 {
                    state = .done
                    return
                }
            }
        }
    }
}
