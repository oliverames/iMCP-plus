import CryptoKit
import Foundation
import MCP

/// `files_download`: puts a file from an https URL into a shared folder, so its bytes never pass through the client.
///
/// The file streams into a hidden `.part` file next to the destination (``FilesDownloadTransfer``), hashed as it
/// arrives. A call that is stopped leaves the `.part`, and the next call with the same url and path resumes it with
/// a Range request. Once the size and SHA-256 match what the client expects, the `.part` is renamed into place; an
/// existing file is replaced only with `overwrite`, and goes to the Trash as `files_write`'s replaced files do.
///
/// Each download is a job. A call waits up to ``inlineWait`` for it and answers with the result; a longer download
/// (or `background: true`) answers with a jobID, and a call with only that jobID reads its status.
enum FilesDownload {
    /// How long a call waits for its download before answering with a jobID instead.
    static let inlineWait: Duration = .seconds(20)

    struct Arguments: Equatable, Sendable {
        var url: URL
        var path: String
        var expectedSHA256: String?
        var expectedSize: Int64?
        var overwrite = false
        var background = false
        /// Whether the call came from another device, which can't reach this Mac's networks through it.
        var publicHostsOnly = false
    }

    /// The arguments of a call that starts a download, checked.
    /// - Parameter allowLoopbackHTTP: Lets tests use plain http on this Mac. The tool never sets it.
    static func parse(_ arguments: [String: Value], allowLoopbackHTTP: Bool = false) throws -> Arguments {
        let urlText = try FilesTools.requiredString("url", in: arguments)
        let path = try FilesTools.requiredString("path", in: arguments)
        do {
            let url = try FilesDownloadRules.validatedURL(urlText, allowLoopbackHTTP: allowLoopbackHTTP)
            let sha = try FilesDownloadRules.validatedSHA256(try FilesTools.string("expectedSHA256", in: arguments))
            var size: Int?
            if let value = arguments["expectedSize"], !value.isNull {
                guard let int = value.intValue else {
                    throw FilesError.invalidArgument("expectedSize must be an integer")
                }
                size = int
            }
            return Arguments(
                url: url,
                path: path,
                expectedSHA256: sha,
                expectedSize: try FilesDownloadRules.validatedExpectedSize(size),
                overwrite: try FilesTools.bool("overwrite", in: arguments) ?? false,
                background: try FilesTools.bool("background", in: arguments) ?? false,
                publicHostsOnly: ToolCallContext.isRemoteClient
            )
        } catch let error as FilesDownloadArgumentError {
            throw FilesError.invalidArgument(error.message)
        } catch let error as FilesDownloadError {
            throw FilesError.invalidArgument(error.localizedDescription)
        }
    }

    // MARK: - Jobs

    /// One download, from the call that started it to its result.
    final class Job: @unchecked Sendable {
        let id: String
        let path: String
        let startedAt = Date()
        let progress = FilesDownloadProgress()
        private let lock = NSLock()
        private var outcome: Result<Value, Error>?
        private var finishedAt: Date?

        init(id: String, path: String) {
            self.id = id
            self.path = path
        }

        var result: Result<Value, Error>? { lock.withLock { outcome } }
        var isRunning: Bool { result == nil }

        func finish(_ result: Result<Value, Error>) {
            lock.withLock {
                outcome = result
                finishedAt = Date()
            }
        }

        /// The job as a status read reports it.
        func value(now: Date = Date()) -> Value {
            let (outcome, finishedAt) = lock.withLock { (self.outcome, self.finishedAt) }
            var object: [String: Value] = [
                "jobID": .string(id),
                "path": .string(path),
                "secondsElapsed": .double(((finishedAt ?? now).timeIntervalSince(startedAt) * 10).rounded() / 10),
            ]
            switch outcome {
            case nil:
                object["status"] = "running"
                object["bytesReceived"] = .int(Int(progress.received))
                if let total = progress.total { object["totalBytes"] = .int(Int(total)) }
                object["resumedFrom"] = .int(Int(progress.resumedFrom))
                object["message"] = .string(
                    "Still downloading. Call files_download with only jobID \(id) to see how far it is."
                )
            case .success(let value):
                for (key, field) in value.objectValue ?? [:] { object[key] = field }
                object["status"] = "finished"
            case .failure(let error):
                object["status"] = "failed"
                object["error"] = .string(error.localizedDescription)
                object["bytesReceived"] = .int(Int(progress.received))
            }
            return .object(object)
        }
    }

    actor Jobs {
        static let shared = Jobs()
        private var jobs: [String: Job] = [:]
        private var order: [String] = []
        private let limit = 50

        /// A new job for `path`, or the running job that already downloads to it.
        func start(path: String) -> (job: Job, isNew: Bool) {
            if let running = order.reversed().compactMap({ jobs[$0] }).first(where: {
                $0.isRunning && $0.path.lowercased() == path.lowercased()
            }) {
                return (running, false)
            }
            let job = Job(id: String(UUID().uuidString.prefix(8)).lowercased(), path: path)
            jobs[job.id] = job
            order.append(job.id)
            while order.count > limit { jobs[order.removeFirst()] = nil }
            return (job, true)
        }

        func job(_ id: String) -> Job? { jobs[id.lowercased()] }
    }

    /// Starts a download and waits up to ``inlineWait`` for it, or answers at once with `background`.
    /// A call that answers before the download ends returns the job's status, which draws no card.
    static func start(
        _ arguments: Arguments,
        provider: any FilesRootProviding,
        wait: Duration = inlineWait
    ) async throws -> Value {
        // A bad path or a file that may not be replaced is refused now, before a job starts.
        try await provider.withAsyncAccess { access in
            let file = try access.resolve(arguments.path)
            guard !file.isRoot, let name = file.canonicalComponents.last else {
                throw FilesError.notAFile(file.displayPath)
            }
            let parent = try FilesDirectory.openParent(of: file)
            if let existing = try parent.status(of: name, displayPath: file.displayPath) {
                try checkReplaceable(existing, overwrite: arguments.overwrite, displayPath: file.displayPath)
            }
        }
        let (job, isNew) = await Jobs.shared.start(path: arguments.path)
        if isNew {
            Task.detached(priority: .userInitiated) {
                do {
                    var value = try await perform(arguments, provider: provider, progress: job.progress)
                    if var object = value.objectValue {
                        object["jobID"] = .string(job.id)
                        value = .object(object)
                    }
                    job.finish(.success(value))
                } catch {
                    job.finish(.failure(error))
                }
            }
        }
        if isNew, !arguments.background {
            let deadline = ContinuousClock.now + wait
            while job.isRunning, ContinuousClock.now < deadline, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
            }
            switch job.result {
            case .success(let value): return value
            case .failure(let error): throw error
            case nil: break
            }
        }
        ToolCallContext.viewData?.set(AppWidget.unchangedKey, .bool(true))
        var status = job.value().objectValue ?? [:]
        if !isNew { status["alreadyRunning"] = true }
        return .object(status)
    }

    // MARK: - The download

    /// Downloads `arguments.url` to `arguments.path`, keeping the shared folders open until it is in place.
    static func perform(
        _ arguments: Arguments,
        provider: any FilesRootProviding,
        progress: FilesDownloadProgress = FilesDownloadProgress(),
        allowLoopbackHTTP: Bool = false
    ) async throws -> Value {
        let started = ContinuousClock.now
        return try await provider.withAsyncAccess { access in
            let file = try access.resolve(arguments.path)
            guard !file.isRoot, let name = file.canonicalComponents.last else {
                throw FilesError.notAFile(file.displayPath)
            }
            let parent = try FilesDirectory.openParent(of: file)
            if let existing = try parent.status(of: name, displayPath: file.displayPath) {
                try checkReplaceable(existing, overwrite: arguments.overwrite, displayPath: file.displayPath)
            }

            let partName = FilesDownloadRules.partName(url: arguments.url, destination: file.displayPath)
            let part = try parent.openFile(
                partName,
                flags: O_RDWR | O_CREAT,
                mode: 0o644,
                displayPath: file.displayPath
            )
            defer { close(part) }
            guard flock(part, LOCK_EX | LOCK_NB) == 0 else {
                throw FilesError.invalidArgument(
                    "\"\(file.displayPath)\" is already being downloaded from this url. Wait for that download to finish."
                )
            }
            var info = Darwin.stat()
            guard fstat(part, &info) == 0 else { throw FilesError.posix(errno, file.displayPath) }
            guard info.st_nlink <= 1 else { throw FilesError.hardLinked(file.displayPath) }

            /// Removes the partial file, but only if it is still the one this call opened.
            func discardPart() {
                var entry = Darwin.stat()
                if fstatat(parent.fd, partName, &entry, AT_SYMLINK_NOFOLLOW) == 0,
                    entry.st_dev == info.st_dev, entry.st_ino == info.st_ino
                {
                    unlinkat(parent.fd, partName, 0)
                }
            }

            // Resume only bytes that can be checked: the server's validator, or the client's SHA-256.
            var offset = Int64(info.st_size)
            let storedValidator = FilesDownloadTransfer.storedValidator(part)
            let canResume =
                offset > 0 && offset <= FilesDownloadRules.maximumBytes
                && (storedValidator != nil || arguments.expectedSHA256 != nil)
                && arguments.expectedSize.map { offset <= $0 } ?? true
            if !canResume, offset > 0 {
                guard ftruncate(part, 0) == 0 else { throw FilesError.posix(errno, file.displayPath) }
                offset = 0
            }

            func transfer(from offset: Int64, validator: String?) async throws -> FilesDownloadTransfer.Outcome {
                let hasher =
                    offset > 0 ? try FilesDownloadTransfer.hasher(over: part, length: offset) : SHA256()
                let request = FilesDownloadTransfer.Request(
                    url: arguments.url,
                    offset: offset,
                    validator: validator,
                    expectedSize: arguments.expectedSize,
                    allowLoopbackHTTP: allowLoopbackHTTP,
                    publicHostsOnly: arguments.publicHostsOnly
                )
                return try await FilesDownloadTransfer(
                    request,
                    descriptor: part,
                    hasher: hasher,
                    progress: progress
                ) { remaining, validator in
                    if let remaining, remaining > 0, let space = FilesOperations.volumeSpace(of: parent) {
                        let needed = remaining + FilesOperations.spaceMargin(total: space.total)
                        guard space.available >= needed else {
                            throw FilesDownloadError.notEnoughSpace(needed: needed, available: space.available)
                        }
                    }
                    FilesDownloadTransfer.storeValidator(validator, on: part)
                }.run()
            }

            let transferStarted = ContinuousClock.now
            let outcome: FilesDownloadTransfer.Outcome
            do {
                do {
                    outcome = try await transfer(from: offset, validator: canResume ? storedValidator : nil)
                } catch FilesDownloadError.rangeNotSatisfiable where offset > 0 {
                    // The server won't resume these bytes: start over.
                    guard ftruncate(part, 0) == 0 else { throw FilesError.posix(errno, file.displayPath) }
                    FilesDownloadTransfer.storeValidator(nil, on: part)
                    outcome = try await transfer(from: 0, validator: nil)
                }
                try FilesDownloadRules.verify(
                    size: outcome.size,
                    sha256: outcome.sha256,
                    expectedSize: arguments.expectedSize,
                    expectedSHA256: arguments.expectedSHA256
                )
            } catch {
                var now = Darwin.stat()
                let isEmpty = fstat(part, &now) == 0 && now.st_size == 0
                switch error {
                case FilesDownloadError.network, is CancellationError:
                    // What arrived is kept, so the next call resumes it.
                    if isEmpty { discardPart() }
                case FilesDownloadError.httpStatus, FilesDownloadError.insecureRedirect,
                    FilesDownloadError.privateHost,
                    FilesDownloadError.notEnoughSpace, FilesDownloadError.unexpectedRange:
                    // Nothing of this answer was written; keep earlier bytes for a later resume.
                    if isEmpty { discardPart() }
                default:
                    // Wrong size, wrong hash, too large, or a disk error: the bytes can't be trusted.
                    discardPart()
                }
                throw error
            }
            let transferSeconds = (ContinuousClock.now - transferStarted).seconds

            guard ftruncate(part, off_t(outcome.size)) == 0 else { throw FilesError.posix(errno, file.displayPath) }
            FilesDownloadTransfer.storeValidator(nil, on: part)
            var entry = Darwin.stat()
            guard fstatat(parent.fd, partName, &entry, AT_SYMLINK_NOFOLLOW) == 0,
                entry.st_dev == info.st_dev, entry.st_ino == info.st_ino
            else { throw FilesError.changedWhileWorking(file.displayPath) }

            let replaced = try place(partName, part: part, as: name, in: parent, arguments: arguments, file: file)
            let seconds = (ContinuousClock.now - started).seconds
            var extra = replaced
            extra["created"] = .bool(replaced.isEmpty)
            extra["sha256"] = .string(outcome.sha256)
            extra["bytesReceived"] = .int(Int(outcome.received))
            extra["resumedFrom"] = .int(Int(outcome.resumedFrom))
            extra["seconds"] = .double((seconds * 100).rounded() / 100)
            extra["bytesPerSecond"] = .int(
                transferSeconds > 0 ? Int((Double(outcome.received) / transferSeconds).rounded()) : 0
            )
            var result = try FilesOperations.changeResult(file, in: parent, extra: extra)
            if var object = result.objectValue, object["size"] == nil {
                object["size"] = .int(Int(outcome.size))
                result = .object(object)
            }
            return result
        }
    }

    /// Throws unless an item at the destination may be replaced by the download.
    static func checkReplaceable(_ existing: stat, overwrite: Bool, displayPath: String) throws {
        if existing.isSymbolicLink { throw FilesError.changedWhileWorking(displayPath) }
        guard existing.isRegularFile else { throw FilesError.notAFile(displayPath) }
        guard overwrite else {
            throw FilesError.invalidArgument(
                "\"\(displayPath)\" already exists. Pass overwrite true to replace it; the file that is there goes to the Trash."
            )
        }
    }

    /// Renames the finished `.part` to `name`, replacing a file there only with `overwrite`.
    /// - Returns: Where a replaced file went, as `files_write` reports it, or nothing for a new file.
    private static func place(
        _ partName: String,
        part: Int32,
        as name: String,
        in parent: FilesDirectory,
        arguments: Arguments,
        file: FilesAccess.Resolved
    ) throws -> [String: Value] {
        if try parent.status(of: name, displayPath: file.displayPath) == nil {
            fsync(part)
            if renameatx_np(parent.fd, partName, parent.fd, name, UInt32(RENAME_EXCL)) == 0 { return [:] }
            let code = errno
            if code == ENOTSUP || code == EINVAL, try parent.status(of: name, displayPath: file.displayPath) == nil {
                guard renameat(parent.fd, partName, parent.fd, name) == 0 else {
                    throw FilesError.posix(errno, file.displayPath)
                }
                return [:]
            }
            guard code == EEXIST else { throw FilesError.posix(code, file.displayPath) }
        }
        // Something is at the name: replace it only as files_write would.
        guard let existing = try parent.status(of: name, displayPath: file.displayPath) else {
            throw FilesError.changedWhileWorking(file.displayPath)
        }
        try checkReplaceable(existing, overwrite: arguments.overwrite, displayPath: file.displayPath)
        let reading = try parent.openFile(name, flags: O_RDONLY, displayPath: file.displayPath)
        defer { close(reading) }
        var checked = Darwin.stat()
        guard fstat(reading, &checked) == 0 else { throw FilesError.posix(errno, file.displayPath) }
        // Keep the old file's Finder tags, other extended attributes, ACL and mode, as files_write does.
        _ = fcopyfile(reading, part, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_ACL))
        fchmod(part, checked.st_mode & 0o7777)
        fsync(part)
        let diskName = URL(fileURLWithPath: try parent.onDiskPath(of: name, displayPath: file.displayPath))
            .lastPathComponent
        return try FilesOperations.replace(
            diskName,
            with: partName,
            in: parent,
            checked: checked,
            requireUnchanged: false,
            displayPath: file.displayPath
        )
    }
}

extension Duration {
    fileprivate var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
