import CryptoKit
import Foundation

/// Why a download was refused or stopped, in words that a client can act on.
enum FilesDownloadError: Error, LocalizedError, Equatable {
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

    /// Throws unless a URL's host is a public name whose every address is public.
    ///
    /// A client on another device could otherwise use this Mac to read what only its networks can reach.
    /// An address that changes after this check gains little, because the certificate must still be valid for the name.
    static func requirePublicHost(
        _ url: URL,
        resolve: ClientMetadataFetcher.Resolver = { try await ClientMetadataFetcher.resolveAddresses($0) }
    ) async throws {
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

    /// The If-Range header for a stored validator. A weak ETag can't be used there, so it gives none.
    static func ifRangeHeader(validator: String?) -> String? {
        guard let validator, !validator.isEmpty, !validator.hasPrefix("W/") else { return nil }
        return validator
    }

    /// The validator a response offers for a later resume: its strong ETag, else its Last-Modified date.
    static func validator(etag: String?, lastModified: String?) -> String? {
        if let etag, !etag.isEmpty, !etag.hasPrefix("W/") { return etag }
        if let lastModified, !lastModified.isEmpty { return lastModified }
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
struct FilesDownloadArgumentError: Error, LocalizedError, Equatable {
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
        var publicHostsOnly = false
        var idleTimeout: TimeInterval = 60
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
        if request.publicHostsOnly { try await FilesDownloadRules.requirePublicHost(request.url) }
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
        guard request.publicHostsOnly, let url = next.url else { return completionHandler(next) }
        let allowed = next
        Task {
            do {
                try await FilesDownloadRules.requirePublicHost(url)
                completionHandler(allowed)
            } catch {
                // The transfer's state is only touched on its queue.
                session.delegateQueue.addOperation {
                    self.fail(error, task)
                    completionHandler(nil)
                }
            }
        }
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
            var total: Int64?
            switch http.statusCode {
            case 206 where request.offset > 0:
                guard let header = http.value(forHTTPHeaderField: "Content-Range"),
                    let range = FilesDownloadRules.parseContentRange(header), let start = range.start
                else { throw FilesDownloadError.unexpectedRange("no usable Content-Range") }
                guard start == request.offset else {
                    throw FilesDownloadError.unexpectedRange("it starts at byte \(start), not \(request.offset)")
                }
                total = try FilesDownloadRules.total(rangeTotal: range.total, start: start, length: length)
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
                total = length
            case 416 where request.offset > 0:
                // Asked for bytes past the end: the file may already be complete.
                let range = http.value(forHTTPHeaderField: "Content-Range").flatMap(
                    FilesDownloadRules.parseContentRange
                )
                guard range?.total == request.offset else { throw FilesDownloadError.rangeNotSatisfiable }
                total = request.offset
            default:
                throw FilesDownloadError.httpStatus(http.statusCode)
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
                FilesDownloadRules.validator(
                    etag: http.value(forHTTPHeaderField: "ETag"),
                    lastModified: http.value(forHTTPHeaderField: "Last-Modified")
                ) ?? (http.statusCode == 206 ? request.validator : nil)
            if http.statusCode == 416 {
                completionHandler(.cancel)
                finish(task: dataTask, error: nil)
                return
            }
            try willWrite(total.map { $0 - position }, validator)
            completionHandler(.allow)
        } catch {
            if failure == nil { failure = error }
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        let limit = request.expectedSize.map { min($0, request.maximumBytes) } ?? request.maximumBytes
        guard position + Int64(data.count) <= limit else {
            let error: FilesDownloadError =
                position + Int64(data.count) > request.maximumBytes
                ? .tooLarge(position + Int64(data.count))
                : .sizeMismatch(expected: limit, actual: position + Int64(data.count))
            fail(error, dataTask)
            return
        }
        do {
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
        } catch {
            fail(error, dataTask)
            return
        }
        hasher.update(data: data)
        position += Int64(data.count)
        received += Int64(data.count)
        progress?.set(received: position)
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
        // A server can send less of the file than was asked for, and say so only in Content-Range.
        if let resumedTotal, position != resumedTotal {
            continuation.resume(
                throwing: FilesDownloadError.network("the server sent \(position) of \(resumedTotal) bytes")
            )
            return
        }
        fsync(descriptor)
        continuation.resume(
            returning: Outcome(
                size: position,
                sha256: hasher.finalize().map { String(format: "%02x", $0) }.joined(),
                resumedFrom: resumedFrom,
                received: received,
                validator: validator
            )
        )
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
