import Darwin
import Foundation
import MCP
import XCTest

final class TerminalCommandTests: XCTestCase {
    /// #77: progress lines written over with a carriage return or an erase-line escape leave only what replaced them.
    func testProgressLinesCollapseToWhatATerminalWouldShow() {
        let raw =
            "Updating marketplace: personal-plugins...\rRefreshing marketplace cache (timeout: 120s)…"
            + "\u{1B}[2K\u{1B}[1G\u{1B}[32m✔\u{1B}[39m Successfully updated marketplace: personal-plugins\n"
        XCTAssertEqual(
            TerminalService.screenText(raw),
            "✔ Successfully updated marketplace: personal-plugins\n"
        )
        XCTAssertEqual(TerminalService.screenText("50%\r100%\ndone\n"), "100%\ndone\n")
        XCTAssertEqual(TerminalService.screenText("one\ntwo\n\u{1B}[1A\u{1B}[2Kthree\n"), "one\nthree\n")
        XCTAssertEqual(TerminalService.screenText("plain text\n"), "plain text\n")
    }

    private let example = "rg [--ignore-case] [--max-count {limit:integer}] {pattern} [{folders...}]"

    func testPlaceholdersBecomeParameters() throws {
        let command = try TerminalCommand(example)
        XCTAssertEqual(command.program, "rg")
        XCTAssertEqual(command.parameters.map(\.name), ["ignore_case", "limit", "pattern", "folders"])
        XCTAssertEqual(command.parameters.map(\.kind), [.flag, .integer, .text, .list])
        XCTAssertEqual(command.parameters.map(\.isRequired), [false, false, true, false])

        let schema = command.inputSchema(descriptions: ["pattern": "What to find"]).objectValue
        XCTAssertEqual(schema?["type"], "object")
        XCTAssertEqual(schema?["required"], ["pattern"])
        XCTAssertEqual(schema?["additionalProperties"], false)
    }

    func testArgumentsKeepEachValueWhole() throws {
        let command = try TerminalCommand(example)
        XCTAssertEqual(
            try command.arguments(for: ["pattern": "a b; rm -rf ~ $(x)"], home: "/h"),
            ["a b; rm -rf ~ $(x)"]
        )
        XCTAssertEqual(
            try command.arguments(
                for: ["pattern": "x", "ignore_case": true, "limit": 3, "folders": ["/a", "/b c"]],
                home: "/h"
            ),
            ["--ignore-case", "--max-count", "3", "x", "/a", "/b c"]
        )
        XCTAssertEqual(try command.arguments(for: ["pattern": "x", "ignore_case": false], home: "/h"), ["x"])
    }

    func testValuesCannotBecomeOptions() throws {
        let command = try TerminalCommand("rg --max-count {limit:integer} {pattern}")
        XCTAssertThrowsError(try command.arguments(for: ["pattern": "--pre=/bin/sh", "limit": 1], home: "/h"))
        // A number may be negative.
        XCTAssertEqual(
            try command.arguments(for: ["pattern": "x", "limit": -1], home: "/h"),
            ["--max-count", "-1", "x"]
        )
        let separated = try TerminalCommand("rg -- {pattern}")
        XCTAssertEqual(try separated.arguments(for: ["pattern": "-x"], home: "/h"), ["--", "-x"])
        let attached = try TerminalCommand("rg --regexp={pattern}")
        XCTAssertEqual(try attached.arguments(for: ["pattern": "-x"], home: "/h"), ["--regexp=-x"])
    }

    func testNoPlaceholderArrangementLetsAValueBecomeAnOption() throws {
        // After an empty value, and with a combining character joined to the dash.
        let joined = try TerminalCommand("rg {prefix}{pattern}")
        XCTAssertThrowsError(try joined.arguments(for: ["prefix": "", "pattern": "--pre=x"], home: "/h"))
        XCTAssertThrowsError(try joined.arguments(for: ["prefix": "-\u{301}x", "pattern": "y"], home: "/h"))
        // An empty list leaves its whole group out, so the option can't take the next word.
        let listed = try TerminalCommand("grep [-e {patterns...}] {file}")
        XCTAssertEqual(try listed.arguments(for: ["patterns": [], "file": "f"], home: "/h"), ["f"])
    }

    func testSeparatorsAndBracketsInsideGroups() throws {
        let separated = try TerminalCommand("rg [-- {path}]")
        XCTAssertEqual(try separated.arguments(for: ["path": "-x"], home: "/h"), ["--", "-x"])
        XCTAssertFalse(try TerminalCommand("git log [-- {paths...}]").acceptsOptions)
        // The group's `--` doesn't protect what comes after the group.
        let later = try TerminalCommand("tool [-- {a}] {b}")
        XCTAssertThrowsError(try later.arguments(for: ["b": "-x"], home: "/h"))
        let nested = try TerminalCommand("jq [--path .a[0]] {file}")
        XCTAssertEqual(
            try nested.arguments(for: ["path": true, "file": "f"], home: "/h"),
            ["--path", ".a[0]", "f"]
        )
    }

    func testBadValuesAreRefused() throws {
        let command = try TerminalCommand("tool {count:integer} [--range {from} {to}]")
        XCTAssertThrowsError(try command.arguments(for: [:], home: "/h"))
        XCTAssertThrowsError(try command.arguments(for: ["count": "3"], home: "/h"))
        XCTAssertThrowsError(try command.arguments(for: ["count": 1, "other": "x"], home: "/h"))
        XCTAssertThrowsError(try command.arguments(for: ["count": 1, "from": "a"], home: "/h"))
        XCTAssertThrowsError(try command.arguments(for: ["count": 1, "from": "a\0", "to": "b"], home: "/h"))
    }

    func testAListOfOptionsIsNotReadOnly() throws {
        let open = try TerminalCommand("git {args...}")
        XCTAssertTrue(open.acceptsOptions)
        XCTAssertFalse(TerminalToolDefinition(isReadOnly: true).isEffectivelyReadOnly(open))
        XCTAssertFalse(try TerminalCommand("git log -- {paths...}").acceptsOptions)
    }

    func testQuotesAndOtherBracesAreLiteral() throws {
        let command = try TerminalCommand(
            #"~/bin/tool -w '%{http_code}' --filter "{a: .b} two words" {} \{name} '[x]' ~/notes "" {value}"#
        )
        XCTAssertEqual(command.program, "~/bin/tool")
        XCTAssertEqual(command.parameters.map(\.name), ["value"])
        XCTAssertEqual(
            try command.arguments(for: ["value": "~/x"], home: "/h"),
            ["-w", "%{http_code}", "--filter", "{a: .b} two words", "{}", "{name}", "[x]", "/h/notes", "", "~/x"]
        )
    }

    func testMistakesAreExplained() {
        for line in [
            "", "{program} x", "[x] y", "bash -c {script}", "/usr/bin/env python", "sudo ls",
            "tool [--a", "tool 'open", "tool {a} {a}", "tool {a:date}", "tool x{a...}", "tool [[--a]]", "tool []",
        ] {
            XCTAssertThrowsError(try TerminalCommand(line), line)
        }
    }
}

final class TerminalRunnerTests: XCTestCase {
    private let runner = TerminalRunner()

    private func run(
        _ program: String,
        _ arguments: [String] = [],
        directory: String? = nil,
        timeout: Int = 20
    ) async throws -> TerminalResult {
        try await runner.run(
            TerminalRequest(
                operation: .run,
                program: program,
                arguments: arguments,
                workingDirectory: directory,
                timeoutSeconds: timeout,
                inheritsPermissions: true
            )
        )
    }

    func testRunsWithoutAShell() async throws {
        let result = try await run("echo", ["$HOME *", ";ls"])
        XCTAssertEqual(result.output, "$HOME * ;ls\n")
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertFalse(result.timedOut)
    }

    func testReportsFailureFolderAndEmptyInput() async throws {
        let failed = try await run("/bin/ls", ["/no/such/path"])
        XCTAssertNotEqual(failed.exitCode, 0)
        XCTAssertTrue(failed.errorOutput.contains("/no/such/path"))
        let folder = try await run("pwd", directory: "/usr")
        XCTAssertEqual(folder.output, "/usr\n")
        // Standard input is empty, so a program that reads it ends.
        let read = try await run("cat")
        XCTAssertEqual(read.exitCode, 0)
    }

    func testAMissingFolderIsNamedWithoutTheHomeFolder() async throws {
        let missing = "no-such-folder-\(UUID().uuidString)"
        do {
            _ = try await run("pwd", directory: "\(NSHomeDirectory())/\(missing)")
            XCTFail("ran in a folder that doesn't exist")
        } catch {
            XCTAssertEqual(ToolErrorText.message(for: error), "The folder ~/\(missing) doesn't exist.")
        }
    }

    func testStopsAProgramThatRunsTooLong() async throws {
        let start = ContinuousClock.now
        let result = try await run("sleep", ["30"], timeout: 1)
        XCTAssertTrue(result.timedOut)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(10))
    }

    func testCutsLongOutput() async throws {
        let result = try await run("head", ["-c", "300000", "/dev/zero"])
        XCTAssertTrue(result.truncated)
        XCTAssertEqual(result.output.utf8.count, TerminalLimits.output)
        XCTAssertEqual(result.exitCode, 0)
    }

    func testRefusesShellsEvenThroughALink() async throws {
        XCTAssertThrowsError(try runner.resolve("/bin/sh"))
        XCTAssertThrowsError(try runner.resolve("zsh"))
        XCTAssertThrowsError(try runner.resolve("relative/tool"))
        XCTAssertThrowsError(try runner.resolve("no-such-program-anywhere"))
        let link = FileManager.default.temporaryDirectory.appendingPathComponent("harmless-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/bin/bash")
        defer { try? FileManager.default.removeItem(at: link) }
        XCTAssertThrowsError(try runner.resolve(link.path))
    }

    /// Without "Use iMCP's permissions", macOS must treat the program as its own responsible process.
    func testPermissionsAreOnlySharedWhenAsked() throws {
        typealias Responsible = @convention(c) (pid_t) -> pid_t
        let symbol = try XCTUnwrap(
            dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        )
        let responsible = unsafeBitCast(symbol, to: Responsible.self)
        for inherits in [false, true] {
            let child = try TerminalRunner.spawn(
                "/bin/sleep",
                arguments: ["5"],
                directory: "/",
                environment: [:],
                inheritsPermissions: inherits
            )
            let owner = responsible(child.processIdentifier)
            killpg(child.processIdentifier, SIGKILL)
            _ = TerminalRunner.collect(child, timeout: .seconds(5))
            if inherits {
                XCTAssertEqual(owner, responsible(getpid()))
            } else {
                XCTAssertEqual(owner, child.processIdentifier)
            }
        }
    }
}

final class TerminalServiceTests: XCTestCase {
    private actor Helper {
        private(set) var runs: [TerminalRequest] = []

        func answer(_ request: TerminalRequest) -> TerminalResponse {
            if request.operation == .resolve {
                let path = request.program.hasPrefix("/") ? request.program : "/opt/bin/\(request.program)"
                return TerminalResponse(path: path)
            }
            runs.append(request)
            return TerminalResponse(
                result: TerminalResult(
                    exitCode: 0,
                    output: "done",
                    errorOutput: "",
                    truncated: false,
                    timedOut: false
                )
            )
        }
    }

    private final class Confirmer: OutboundConfirming, @unchecked Sendable {
        var answer = OutboundConfirmationAnswer.declined
        var whileOpen: () -> Void = {}
        private(set) var requests: [OutboundConfirmationRequest] = []

        func confirm(_ request: OutboundConfirmationRequest) async -> OutboundConfirmationAnswer {
            requests.append(request)
            whileOpen()
            return answer
        }
    }

    private struct Folders: FilesRootProviding {
        var roots: [FilesRoot]
        func statuses() -> [FilesRootStatus] {
            roots.map { FilesRootStatus(name: $0.name, path: $0.url.path, state: .available) }
        }
        func withAccess<T>(_ body: (FilesAccess) throws -> T) throws -> T { try body(FilesAccess(roots: roots)) }
    }

    private func makeService(
        _ definitions: [TerminalToolDefinition],
        roots: [FilesRoot] = []
    ) throws -> (TerminalService, Helper, Confirmer, UserDefaults) {
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "TerminalTests.\(UUID().uuidString)"))
        let store = TerminalToolStore(defaults: defaults)
        for definition in definitions { try store.save(definition) }
        let helper = Helper()
        let confirmer = Confirmer()
        let service = TerminalService(
            store: store,
            transport: { await helper.answer($0) },
            confirmer: confirmer,
            home: "/Users/someone",
            roots: Folders(roots: roots)
        )
        return (service, helper, confirmer, defaults)
    }

    /// A shared folder on disk, removed after the test, and its canonical path.
    private func makeFolder() throws -> (root: FilesRoot, path: String) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("TerminalShared-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let path = try XCTUnwrap(FilesAccess.realPath(url.path))
        return (FilesRoot(name: "Shared", url: URL(fileURLWithPath: path)), path)
    }

    /// A tool for one of the catalog's read-only commands, the only kind that can be read-only.
    private let reader = TerminalToolDefinition(
        name: "read",
        summary: "Reads.",
        command: "/usr/bin/plutil -p {file}",
        isReadOnly: true
    )
    private let writer = TerminalToolDefinition(
        name: "write",
        summary: "Writes.",
        command: "touch {file}",
        workingDirectory: "~/work"
    )

    func testWriteToolsNeedAllowWrites() throws {
        let (service, _, _, defaults) = try makeService([reader, writer])
        XCTAssertEqual(
            service.listedTools(defaults: defaults).map(\.name),
            ["terminal_discover", "terminal_job", "terminal_read"]
        )
        ServiceWrites.setEnabled(true, serviceID: service.serviceID, defaults: defaults)
        XCTAssertEqual(
            service.listedTools(defaults: defaults).map(\.name),
            ["terminal_discover", "terminal_job", "terminal_read", "terminal_write"]
        )
        XCTAssertEqual(service.writeToolNames, ["terminal_write"])
    }

    func testADeclinedRunNeverReachesTheHelper() async throws {
        let (service, helper, confirmer, defaults) = try makeService([writer])
        let tool = try XCTUnwrap(service.tools.first { $0.name == "terminal_write" })
        // With "Allow tools that make changes" off, nobody is asked and nothing runs.
        do {
            _ = try await tool.callAsFunction(["file": "x"])
            XCTFail("A change needs the setting.")
        } catch is WritesDisabledError {}
        XCTAssertTrue(confirmer.requests.isEmpty)
        ServiceWrites.setEnabled(true, serviceID: service.serviceID, defaults: defaults)
        do {
            _ = try await tool.callAsFunction(["file": "a\u{202E}b"])
            XCTFail("A declined run must fail.")
        } catch is OutboundConfirmationError {}
        let declined = await helper.runs
        XCTAssertTrue(declined.isEmpty)
        XCTAssertEqual(confirmer.requests.first?.body, "1. \"a\\u{202E}b\"")

        confirmer.answer = .approved
        let value = try await tool.callAsFunction(["file": "x"])
        XCTAssertEqual(value, ["output": "done"])
        let run = await helper.runs.first
        XCTAssertEqual(run?.program, "/opt/bin/touch")
        XCTAssertEqual(run?.arguments, ["x"])
        XCTAssertEqual(run?.workingDirectory, "/Users/someone/work")
        XCTAssertEqual(run?.inheritsPermissions, false)
    }

    func testAnApprovedRunStopsWhenWritesAreTurnedOffWhileTheWindowIsOpen() async throws {
        for arguments: [String: Value] in [["file": "x"], ["file": "x", "run_in_background": true]] {
            let (service, helper, confirmer, defaults) = try makeService([writer])
            ServiceWrites.setEnabled(true, serviceID: service.serviceID, defaults: defaults)
            confirmer.answer = .approved
            confirmer.whileOpen = {
                ServiceWrites.setEnabled(false, serviceID: service.serviceID, defaults: defaults)
            }
            let tool = try XCTUnwrap(service.tools.first { $0.name == "terminal_write" })
            do {
                _ = try await tool.callAsFunction(arguments)
                XCTFail("The run went ahead after writes were turned off")
            } catch is WritesDisabledError {}
            let runs = await helper.runs
            XCTAssertTrue(runs.isEmpty)
        }
    }

    /// A background run is approved like any other, answers with a job at once, and keeps its result
    /// for terminal_job.
    func testABackgroundRunIsApprovedFirstAndReadLater() async throws {
        let (service, helper, confirmer, defaults) = try makeService([writer])
        ServiceWrites.setEnabled(true, serviceID: service.serviceID, defaults: defaults)
        let tool = try XCTUnwrap(service.tools.first { $0.name == "terminal_write" })
        do {
            _ = try await tool.callAsFunction(["file": "x", "run_in_background": true])
            XCTFail("A declined run must fail.")
        } catch is OutboundConfirmationError {}
        let declined = await helper.runs
        XCTAssertTrue(declined.isEmpty)

        confirmer.answer = .approved
        let started = try await tool.callAsFunction(["file": "x", "run_in_background": true])
        XCTAssertEqual(started.objectValue?["status"], "running")
        let id = try XCTUnwrap(started.objectValue?["job_id"]?.stringValue)
        let reader = try XCTUnwrap(service.tools.first { $0.name == "terminal_job" })
        XCTAssertFalse(reader.isWrite)
        var job: [String: Value] = [:]
        for _ in 0 ..< 200 {
            let read = try await reader.callAsFunction(["job_id": .string(id)])
            job = try XCTUnwrap(read.objectValue)
            if job["status"] != "running" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(job["status"], "finished")
        XCTAssertEqual(job["output"], "done")
        // The argument is iMCP+'s own and never reaches the program.
        let run = await helper.runs.first
        XCTAssertEqual(run?.arguments, ["x"])
    }

    /// The helper doesn't stop a command when its caller goes away, so the run has to stay readable.
    func testARunWhoseCallerLeftCanStillBeRead() async throws {
        let (folder, path) = try makeFolder()
        FileManager.default.createFile(atPath: path + "/x", contents: Data())
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "TerminalTests.\(UUID().uuidString)"))
        let store = TerminalToolStore(defaults: defaults)
        try store.save(reader)
        let running = expectation(description: "The command started.")
        let (gate, release) = AsyncStream<Void>.makeStream()
        let service = TerminalService(
            store: store,
            transport: { request in
                if request.operation == .resolve { return TerminalResponse(path: request.program) }
                running.fulfill()
                for await _ in gate {}
                return TerminalResponse(
                    result: TerminalResult(
                        exitCode: 0,
                        output: "late",
                        errorOutput: "",
                        truncated: false,
                        timedOut: false
                    )
                )
            },
            confirmer: Confirmer(),
            home: "/Users/someone",
            roots: Folders(roots: [folder])
        )
        let tool = try XCTUnwrap(service.tools.first { $0.name == "terminal_read" })
        let jobs = try XCTUnwrap(service.tools.first { $0.name == "terminal_job" })
        func list(for client: String) async throws -> [Value] {
            try await ToolCallContext.$clientName.withValue(client) {
                try await jobs.callAsFunction([:]).objectValue?["runs"]?.arrayValue ?? []
            }
        }
        let client = UUID().uuidString
        let call = Task {
            try await ToolCallContext.$clientName.withValue(client) {
                try await tool.callAsFunction(["file": .string(path + "/x")])
            }
        }
        await fulfillment(of: [running], timeout: 5)
        call.cancel()
        do {
            _ = try await call.value
            XCTFail("The cancelled call returned a result.")
        } catch is CancellationError {}

        let runs = try await list(for: client)
        XCTAssertEqual(runs.count, 1)
        XCTAssertEqual(runs.first?.objectValue?["status"], "running")
        let others = try await list(for: UUID().uuidString)
        XCTAssertTrue(others.isEmpty)

        release.finish()
        let id = try XCTUnwrap(runs.first?.objectValue?["job_id"])
        // A different client must not be able to read another client's terminal run by job_id.
        do {
            _ = try await ToolCallContext.$clientName.withValue(UUID().uuidString) {
                try await jobs.callAsFunction(["job_id": id])
            }
            XCTFail("Another client must not read this run.")
        } catch is TerminalError {}
        var job: [String: Value] = [:]
        for _ in 0 ..< 200 {
            job =
                try await ToolCallContext.$clientName.withValue(client) {
                    try await jobs.callAsFunction(["job_id": id]).objectValue ?? [:]
                }
            if job["status"] != "running" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(job["output"], "late")
    }

    /// The longest time limit is a setting, and a tool saved with a longer one is held to it.
    func testTheLongestTimeLimitIsASettingThatHoldsSavedTools() async throws {
        var long = writer
        long.timeoutSeconds = 3_600
        let (service, helper, confirmer, defaults) = try makeService([long])
        XCTAssertEqual(TerminalLimits.maximumTimeout(defaults: defaults), 3_600)
        ServiceWrites.setEnabled(true, serviceID: service.serviceID, defaults: defaults)
        confirmer.answer = .approved
        let tool = try XCTUnwrap(service.tools.first { $0.name == "terminal_write" })
        _ = try await tool.callAsFunction(["file": "x"])
        defaults.set(600, forKey: TerminalLimits.maximumTimeoutKey)
        XCTAssertEqual(TerminalLimits.maximumTimeout(defaults: defaults), 600)
        _ = try await tool.callAsFunction(["file": "x"])
        let limits = await helper.runs.map(\.timeoutSeconds)
        XCTAssertEqual(limits, [3_600, 600])
    }

    func testTheSavedPathIsTheOneThatRuns() async throws {
        var pinned = reader
        pinned.programPath = "/usr/bin/plutil"
        let (folder, path) = try makeFolder()
        FileManager.default.createFile(atPath: path + "/x", contents: Data())
        let (service, helper, _, _) = try makeService([pinned], roots: [folder])
        _ = try await XCTUnwrap(service.tools.first { $0.name == "terminal_read" })
            .callAsFunction(["file": .string(path + "/x")])
        let run = await helper.runs.first
        XCTAssertEqual(run?.program, "/usr/bin/plutil")
    }

    func testReadOnlyToolsDoNotAskOnlyInsideTheSharedFolders() async throws {
        let (folder, path) = try makeFolder()
        FileManager.default.createFile(atPath: path + "/x", contents: Data())
        let (service, helper, confirmer, defaults) = try makeService([reader], roots: [folder])
        let tool = try XCTUnwrap(service.tools.first { $0.name == "terminal_read" })
        XCTAssertFalse(tool.isWrite)
        _ = try await tool.callAsFunction(["file": .string(path + "/x")])
        XCTAssertTrue(confirmer.requests.isEmpty)
        let runs = await helper.runs
        XCTAssertEqual(runs.count, 1)

        // Outside the shared folders it is a change. A call that didn't come through `ToolCallApproval`,
        // or whose caller may only read, never gets as far as the setting or the approval.
        for mayMakeChanges in [nil, false] as [Bool?] {
            do {
                if let mayMakeChanges {
                    _ = try await ToolCallContext.$mayMakeChanges.withValue(mayMakeChanges) {
                        try await tool.callAsFunction(["file": "/etc/hosts"])
                    }
                } else {
                    _ = try await tool.callAsFunction(["file": "/etc/hosts"])
                }
                XCTFail("A caller that may only read must be refused.")
            } catch is ToolNotAllowedError {}
        }
        func change() async throws -> Value {
            try await ToolCallContext.$mayMakeChanges.withValue(true) {
                try await tool.callAsFunction(["file": "/etc/hosts"])
            }
        }
        // A caller that may change things needs the setting, and then the approval.
        do {
            _ = try await change()
            XCTFail("A read outside the shared folders needs the setting.")
        } catch is WritesDisabledError {}
        ServiceWrites.setEnabled(true, serviceID: service.serviceID, defaults: defaults)
        XCTAssertTrue(confirmer.requests.isEmpty)
        do {
            _ = try await change()
            XCTFail("A declined run must fail.")
        } catch is OutboundConfirmationError {}
        XCTAssertEqual(confirmer.requests.count, 1)
        let after = await helper.runs
        XCTAssertEqual(after.count, 1)
    }

    func testReadOnlyCommandsStayInsideTheSharedFolders() async throws {
        let (folder, path) = try makeFolder()
        let outside = try makeFolder().path
        try FileManager.default.createDirectory(atPath: path + "/.ssh", withIntermediateDirectories: true)
        for file in [path + "/doc.md", path + "/.ssh/id_ed25519", outside + "/doc.md"] {
            FileManager.default.createFile(atPath: file, contents: Data("# x".utf8))
        }
        let pandoc = TerminalService.definition(forProgramAt: "/opt/homebrew/bin/pandoc")
        let (service, helper, confirmer, defaults) = try makeService([pandoc], roots: [folder])
        ServiceWrites.setEnabled(true, serviceID: service.serviceID, defaults: defaults)
        let tool = try XCTUnwrap(service.tools.first { $0.name == "terminal_pandoc" })
        func read(_ input: String) async throws -> Value {
            try await tool.callAsFunction(["args": ["--sandbox", "--to", "plain", .string(input)]])
        }

        _ = try await read(path + "/doc.md")
        XCTAssertTrue(confirmer.requests.isEmpty, "A document in a shared folder is read without asking.")
        // Outside the folders, in a credential folder inside one, or on the network, the run asks.
        for input in [outside + "/doc.md", path + "/.ssh/id_ed25519", "https://example.com/doc.md", path + "/none.md"] {
            do {
                _ = try await read(input)
                XCTFail("\(input) must ask.")
            } catch is OutboundConfirmationError {}
        }
        XCTAssertEqual(confirmer.requests.count, 4)

        // With no folder shared, nothing reads without asking.
        let (unshared, _, unsharedConfirmer, unsharedDefaults) = try makeService([pandoc])
        ServiceWrites.setEnabled(true, serviceID: unshared.serviceID, defaults: unsharedDefaults)
        do {
            _ = try await XCTUnwrap(unshared.tools.first { $0.name == "terminal_pandoc" })
                .callAsFunction(["args": ["--sandbox", "--to", "plain", .string(path + "/doc.md")]])
            XCTFail("Without shared folders the run must ask.")
        } catch is OutboundConfirmationError {}
        XCTAssertEqual(unsharedConfirmer.requests.count, 1)
        let runs = await helper.runs
        XCTAssertEqual(runs.count, 1)
    }

    func testTheStoreKeepsNamesUniqueAndValid() throws {
        let (service, _, _, _) = try makeService([reader])
        var copy = writer
        copy.name = "read"
        XCTAssertThrowsError(try service.store.save(copy))
        copy.name = "Bad Name"
        XCTAssertThrowsError(try service.store.save(copy))
        service.store.remove(reader.id)
        XCTAssertEqual(service.tools.map(\.name), ["terminal_discover", "terminal_job"])
    }

    func testOnlyTheCatalogsCurrentCommandsAreReadOnly() throws {
        // A tool written by hand, or saved with a command that the catalog no longer runs without asking,
        // is a tool that changes things, however it is marked.
        for command in ["cat {file}", "git -C {repo} status --short", "/usr/bin/mdfind -onlyin {folder} {query}"] {
            let saved = TerminalToolDefinition(name: "saved", summary: "Saved.", command: command, isReadOnly: true)
            let (service, _, _, _) = try makeService([saved])
            let tool = try XCTUnwrap(service.tools.first { $0.name == "terminal_saved" })
            XCTAssertTrue(tool.isWrite, command)
        }
        XCTAssertTrue(reader.isEffectivelyReadOnly(try TerminalCommand(reader.command)))
    }

    func testReadOnlyFormsOfAnAnyArgumentsToolRunWithoutAsking() async throws {
        var git = TerminalService.definition(forProgramAt: "/usr/bin/git")
        // Commands saved with the tool, by hand or from an earlier catalog, don't run without asking.
        git.readOnlyCommands = ["git -C {repo} status --porcelain"]
        let (folder, path) = try makeFolder()
        let repo = path + "/r"
        try FileManager.default.createDirectory(atPath: repo + "/.git/objects", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: repo + "/.git/HEAD", contents: Data())
        let (service, helper, confirmer, defaults) = try makeService([git], roots: [folder])
        // It can run anything, so it is never a reader, and isn't offered while changes are off.
        XCTAssertFalse(service.listedTools(defaults: defaults).contains { $0.name == "terminal_git" })
        ServiceWrites.setEnabled(true, serviceID: service.serviceID, defaults: defaults)
        let tool = try XCTUnwrap(service.tools.first { $0.name == "terminal_git" })
        XCTAssertTrue(tool.isWrite)
        XCTAssertFalse(ToolPermissions.readOnly.allows(tool))
        XCTAssertFalse(tool.description.contains("--porcelain"))

        func history(_ repo: String) throws -> [Value] {
            try TerminalCommand(TerminalCatalog.gitLog).arguments(for: ["repo": .string(repo), "count": 5], home: "/h")
                .map { .string($0) }
        }
        _ = try await tool.callAsFunction(["args": .array(try history(repo))])
        XCTAssertTrue(confirmer.requests.isEmpty)
        let quiet = await helper.runs
        XCTAssertEqual(quiet.count, 1)
        XCTAssertEqual(quiet.first?.environment, TerminalCatalog.gitEnvironment)

        // Anything but a current read-only command asks: another command, the saved command,
        // a read-only command with something added, and a repository outside the shared folders.
        let added = try history(repo) + ["-p"]
        let outside = try history("/tmp")
        for args: [Value] in [["push"], ["-C", .string(repo), "status", "--short"], added, outside] {
            do {
                _ = try await tool.callAsFunction(["args": .array(args)])
                XCTFail("\(args) must ask.")
            } catch is OutboundConfirmationError {}
        }
        XCTAssertEqual(confirmer.requests.count, 4)
        let after = await helper.runs
        XCTAssertEqual(after.count, 1)
    }

    func testGitReadOnlyRunWithAlternatesOutsideSharedFoldersAsks() async throws {
        var git = TerminalService.definition(forProgramAt: "/usr/bin/git")
        git.readOnlyCommands = ["git -C {repo} status --porcelain"]
        let (folder, path) = try makeFolder()
        let repo = path + "/r"
        try FileManager.default.createDirectory(
            atPath: repo + "/.git/objects/info",
            withIntermediateDirectories: true
        )
        FileManager.default.createFile(atPath: repo + "/.git/HEAD", contents: Data())
        let outside = "/tmp/imcp-git-alternates-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: outside) }
        try "\(outside)\n".write(
            toFile: repo + "/.git/objects/info/alternates",
            atomically: true,
            encoding: .utf8
        )
        let (service, helper, confirmer, defaults) = try makeService([git], roots: [folder])
        ServiceWrites.setEnabled(true, serviceID: service.serviceID, defaults: defaults)
        let tool = try XCTUnwrap(service.tools.first { $0.name == "terminal_git" })
        let args: [Value] =
            try TerminalCommand(TerminalCatalog.gitLog)
            .arguments(for: ["repo": .string(repo), "count": 5], home: "/h")
            .map { .string($0) }

        // An alternate outside the shared folders reads outside them: the run must ask.
        do {
            _ = try await tool.callAsFunction(["args": .array(args)])
            XCTFail("a git run whose alternates point outside must ask")
        } catch is OutboundConfirmationError {}
        XCTAssertEqual(confirmer.requests.count, 1)
        let blocked = await helper.runs
        XCTAssertEqual(blocked.count, 0)

        // Without the alternates file the same run is read-only again.
        try FileManager.default.removeItem(atPath: repo + "/.git/objects/info/alternates")
        _ = try await tool.callAsFunction(["args": .array(args)])
        XCTAssertEqual(confirmer.requests.count, 1)
        let after = await helper.runs
        XCTAssertEqual(after.count, 1)
    }

    func testReadOnlyRunsSeeNoSharedFoldersWhileFilesIsOff() throws {
        let (folder, _) = try makeFolder()
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "TerminalFiles.\(UUID().uuidString)"))
        let roots = TerminalFilesRoots(folders: Folders(roots: [folder]), defaults: defaults)
        XCTAssertEqual(try roots.withAccess { $0.roots }, [])
        XCTAssertTrue(roots.statuses().isEmpty)
        defaults.set(true, forKey: TerminalFilesRoots.filesEnabledKey)
        XCTAssertEqual(try roots.withAccess { $0.roots }, [folder])
    }

    func testAToolWithoutReadOnlyCommandsIsNotOfferedWhileChangesAreOff() throws {
        let tool = TerminalService.definition(forProgramAt: "/opt/homebrew/bin/tokei")
        XCTAssertEqual(tool.name, "tokei")
        XCTAssertEqual(tool.command, "/opt/homebrew/bin/tokei {args...}")
        let (service, _, _, defaults) = try makeService([tool])
        XCTAssertFalse(service.listedTools(defaults: defaults).contains { $0.name == "terminal_tokei" })
        ServiceWrites.setEnabled(true, serviceID: service.serviceID, defaults: defaults)
        XCTAssertTrue(service.listedTools(defaults: defaults).contains { $0.name == "terminal_tokei" })
        // A catalog program gets the catalog's read-only commands, even when saved without them.
        var git = TerminalService.definition(forProgramAt: "/usr/bin/git")
        git.readOnlyCommands = []
        let command = try TerminalCommand(git.command)
        XCTAssertFalse(git.allReadOnlyCommands(for: command).isEmpty)
        XCTAssertEqual(TerminalCommand.quoted("/Users/x y/bin/it's"), #"'/Users/x y/bin/it'\''s'"#)
        XCTAssertEqual(
            try TerminalCommand(TerminalCommand.quoted("/Users/x y/bin/it's") + " {args...}").program,
            "/Users/x y/bin/it's"
        )
    }

    func testReadOnlyFormsMustFitTheTool() throws {
        var tool = TerminalToolDefinition(name: "git", summary: "Runs git.", command: "git {args...}")
        tool.readOnlyCommands = ["rg {pattern}"]
        XCTAssertThrowsError(try tool.validate(against: []), "A form of another program.")
        tool.readOnlyCommands = ["git log {rest...}"]
        XCTAssertThrowsError(try tool.validate(against: []), "A form that takes options.")
        tool.readOnlyCommands = ["git status"]
        tool.command = "git status {file}"
        XCTAssertThrowsError(try tool.validate(against: []), "Forms are only for a tool that takes any arguments.")
    }

    func testEachProgramGetsOneTool() throws {
        let (service, _, _, _) = try makeService([writer])
        var second = TerminalToolDefinition(name: "touch2", summary: "Touches.", command: "touch {args...}")
        XCTAssertThrowsError(try service.store.save(second)) { error in
            XCTAssertTrue("\(error)".contains("terminal_write already runs touch"), "\(error)")
        }
        second.command = "cat {file}"
        XCTAssertNoThrow(try service.store.save(second))
        // Changing a tool that is already saved is still allowed.
        var edited = writer
        edited.summary = "Touches a file."
        XCTAssertNoThrow(try service.store.save(edited))
    }

    func testToolsSavedByAnEarlierVersionStillLoad() throws {
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "TerminalTests.\(UUID().uuidString)"))
        let old =
            #"[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"read","summary":"Reads.","command":"cat {file}","programPath":"/bin/cat","parameterDescriptions":{},"isReadOnly":true,"confirmsEachRun":true,"inheritsPermissions":false,"workingDirectory":"","timeoutSeconds":60}]"#
        defaults.set(Data(old.utf8), forKey: TerminalToolStore.defaultsKey)
        let loaded = TerminalToolStore(defaults: defaults).definitions
        XCTAssertEqual(loaded.map(\.name), ["read"])
        XCTAssertEqual(loaded.first?.readOnlyCommands, [])
    }

    func testToolsOfOneProgramFoldIntoTheAnyArgumentsTool() throws {
        let path = "/usr/bin/xcodebuild"
        let general = TerminalToolDefinition(
            name: "xcodebuild",
            summary: "Runs xcodebuild.",
            command: "\(path) {args...}",
            programPath: path,
            inheritsPermissions: true
        )
        var list = TerminalToolDefinition(
            name: "xcodebuild_list",
            summary: "Lists.",
            command: "\(path) -list [-project {project}]",
            programPath: path,
            isReadOnly: true
        )
        list.timeoutSeconds = 30
        var build = TerminalToolDefinition(
            name: "xcodebuild_build",
            summary: "Builds.",
            command: "\(path) build -scheme {scheme}",
            programPath: path
        )
        build.timeoutSeconds = 600
        let ffmpegList = TerminalToolDefinition(
            name: "ffmpeg_encoders",
            summary: "Lists encoders.",
            command: "ffmpeg -hide_banner -encoders",
            programPath: "/opt/homebrew/bin/ffmpeg"
        )
        let (kept, removed) = TerminalToolStore.consolidated([list, general, build, ffmpegList])
        XCTAssertEqual(
            kept.map(\.name),
            ["xcodebuild", "ffmpeg_encoders"],
            "Without an any-arguments tool, nothing folds."
        )
        XCTAssertEqual(Set(removed.map(\.name)), ["xcodebuild_list", "xcodebuild_build"])
        let merged = try XCTUnwrap(kept.first)
        XCTAssertEqual(merged.id, general.id)
        XCTAssertEqual(merged.timeoutSeconds, 600)
        XCTAssertTrue(merged.inheritsPermissions)
        XCTAssertTrue(merged.readOnlyCommands.contains(list.command), "A read-only tool keeps running without asking.")
        XCTAssertFalse(merged.readOnlyCommands.contains(build.command))
        let catalog = try XCTUnwrap(TerminalCatalog.entries.first { $0.program == path })
        XCTAssertTrue(Set(catalog.readOnlyCommands).isSubset(of: merged.readOnlyCommands))
        XCTAssertNoThrow(try merged.validate(against: []))

        // It happens once per Mac.
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "TerminalTests.\(UUID().uuidString)"))
        defaults.set(try JSONEncoder().encode([list, general, build]), forKey: TerminalToolStore.defaultsKey)
        let store = TerminalToolStore(defaults: defaults)
        XCTAssertEqual(Set(store.consolidateOnce()), ["terminal_xcodebuild_list", "terminal_xcodebuild_build"])
        XCTAssertEqual(store.definitions.map(\.name), ["xcodebuild"])
        XCTAssertEqual(store.consolidateOnce(), [])
    }

    func testFailuresCarryTheProgramsOutput() {
        let failed = TerminalResult(exitCode: 2, output: "half", errorOutput: "why", truncated: false, timedOut: false)
        XCTAssertThrowsError(try TerminalService.value(from: failed, timeoutSeconds: 5)) { error in
            XCTAssertTrue("\(error)".contains("exit status 2"))
            XCTAssertTrue("\(error)".contains("why"))
            XCTAssertTrue("\(error)".contains("half"))
        }
    }
}

final class TerminalCatalogTests: XCTestCase {
    private var templates: [(entry: TerminalCatalogEntry, template: TerminalCatalogEntry.Template)] {
        TerminalCatalog.entries.flatMap { entry in entry.templates.map { (entry, $0) } }
    }

    func testClaudeCodeIsOneToolWhoseListingsRunWithoutAsking() throws {
        let entry = try XCTUnwrap(TerminalCatalog.entries.first { $0.program == "claude" })
        let definition = entry.definition(programPath: "/Users/someone/.local/bin/claude")
        XCTAssertEqual(definition.toolName, "terminal_claude")
        XCTAssertEqual(Set(definition.readOnlyCommands), ["claude --version", "claude plugin list"])
        // A prompt can change files, and listing MCP servers starts each one, so both ask.
        XCTAssertFalse(definition.readOnlyCommands.contains { $0.contains("-p") })
        XCTAssertFalse(definition.readOnlyCommands.contains("claude mcp list"))
    }

    func testTheOtherToolsFilterMatchesNameAndFolderWords() {
        let tools = [
            TerminalOtherTool(name: "claude", path: "/Users/someone/.local/bin/claude", isScript: false),
            TerminalOtherTool(name: "cmdr", path: "/usr/local/bin/cmdr", isScript: true),
            TerminalOtherTool(name: "rg", path: "/opt/homebrew/bin/rg", isScript: false),
        ]
        XCTAssertEqual(TerminalDiscovery.matching(tools, filter: "  ").map(\.name), ["claude", "cmdr", "rg"])
        XCTAssertEqual(TerminalDiscovery.matching(tools, filter: "CLAUDE").map(\.name), ["claude"])
        XCTAssertEqual(TerminalDiscovery.matching(tools, filter: ".local").map(\.name), ["claude"])
        XCTAssertEqual(TerminalDiscovery.matching(tools, filter: "local c").map(\.name), ["claude", "cmdr"])
        XCTAssertTrue(TerminalDiscovery.matching(tools, filter: "zzz").isEmpty)
    }

    func testEveryShippedTemplateIsAValidTool() throws {
        XCTAssertEqual(Set(templates.map(\.template.name)).count, templates.count, "Tool names are unique.")
        XCTAssertEqual(Set(TerminalCatalog.entries.map(\.program)).count, TerminalCatalog.entries.count)
        for (entry, template) in templates {
            let definition = template.definition(programPath: entry.program)
            let command = try definition.validate(against: [])
            XCTAssertTrue(
                entry.program.hasSuffix(command.program) || entry.program == command.program,
                "\(template.name) runs \(command.program), not \(entry.program)"
            )
            if template.isReadOnly {
                XCTAssertFalse(command.acceptsOptions, "\(template.name) lets a client add options.")
                XCTAssertTrue(definition.isEffectivelyReadOnly(command))
            }
            // Every described parameter exists, so none is left over after a rename.
            let names = Set(command.parameters.map(\.name))
            XCTAssertTrue(
                Set(template.parameterDescriptions.keys).isSubset(of: names),
                "\(template.name) describes a parameter it doesn't have."
            )
            XCTAssertFalse(template.summary.contains("—"))
        }
        XCTAssertEqual(Set(TerminalCatalog.entries.map(\.toolName)).count, TerminalCatalog.entries.count)
        for entry in TerminalCatalog.entries {
            let definition = entry.definition(programPath: entry.program)
            let command = try definition.validate(against: [])
            XCTAssertTrue(command.acceptsOptions, "\(entry.title) takes any arguments.")
            XCTAssertEqual(
                try definition.readOnlyForms(for: command).count,
                entry.templates.filter(\.isReadOnly).count,
                "\(entry.title): every read-only command runs without asking."
            )
            XCTAssertFalse(definition.summary.contains("—"))
        }
    }

    func testReadOnlyFormsRecognizeOnlyTheArgumentsTheyCouldMake() throws {
        let rg = try TerminalCommand(
            "rg [--ignore-case] [--glob {glob}] [--max-count {limit:integer}] -- {pattern} {folder}"
        )
        let home = "/Users/someone"
        XCTAssertTrue(rg.produces(["--", "todo", "/src"], home: home))
        XCTAssertTrue(rg.produces(["--ignore-case", "--max-count", "3", "--", "-x", "/src"], home: home))
        XCTAssertFalse(rg.produces(["--max-count", "three", "--", "x", "/src"], home: home))
        XCTAssertFalse(rg.produces(["--pre", "sh", "--", "x", "/src"], home: home))
        XCTAssertFalse(rg.produces(["--", "x"], home: home))
        XCTAssertFalse(rg.produces(["--", "x", "/src", "extra"], home: home))

        // A value that would be read as an option is refused here as it is when filling the line in.
        let jq = try TerminalCommand("jq [--raw-output] {filter} {file}")
        XCTAssertTrue(jq.produces([".a", "f.json"], home: home))
        XCTAssertFalse(jq.produces(["--from-file", "f.json"], home: home))

        let log = try TerminalCommand("git -C {repo} log --oneline [-n {count:integer}] [-- {paths...}]")
        XCTAssertTrue(log.produces(["-C", "/r", "log", "--oneline", "--", "a", "b"], home: home))
        XCTAssertTrue(log.produces(["-C", "/r", "log", "--oneline"], home: home))
        // After --, paths are only paths, whatever they start with.
        XCTAssertTrue(log.produces(["-C", "/r", "log", "--oneline", "--", "a", "-p"], home: home))
        XCTAssertFalse(log.produces(["-C", "/r", "log", "--oneline", "-p"], home: home))
    }

    func testCommandsThatReachTheNetworkOrRunAProjectsCodeAsk() throws {
        func forms(_ program: String) throws -> [String] {
            try XCTUnwrap(TerminalCatalog.entries.first { $0.program == program }).readOnlyCommands
        }
        // Network: GitHub, video pages, Homebrew's index. Project code: Swift packages and MCP servers.
        XCTAssertEqual(try forms("gh"), [])
        XCTAssertEqual(try forms("yt-dlp"), [])
        XCTAssertEqual(try forms("/usr/bin/xcodebuild"), [])
        XCTAssertEqual(try forms("brew"), ["brew list [--versions] [--cask]"])
        XCTAssertEqual(try forms("pandoc"), ["pandoc --sandbox --to plain {input}"])
        XCTAssertTrue(try forms("ffprobe").allSatisfy { $0.contains("-protocol_whitelist file") })
        // Spotlight can't be kept out of credential folders below the one it searches.
        XCTAssertEqual(try forms("/usr/bin/mdfind"), [])
        // A jq filter can import JSON files, so one that does asks.
        XCTAssertFalse(
            TerminalCatalog.readOnlyRunAllows(program: "jq", values: ["filter": "import \"a\" as $a; $a"]) { _ in true }
        )
        XCTAssertTrue(TerminalCatalog.readOnlyRunAllows(program: "jq", values: ["filter": ".a"]) { _ in true })
    }

    func testFolderSearchesSkipCredentialFoldersWhateverTheCallerAsks() throws {
        let home = "/h"
        for line in try XCTUnwrap(TerminalCatalog.entries.first { $0.program == "rg" }).readOnlyCommands {
            let rg = try TerminalCommand(line)
            let given: [String: Value] = ["glob": "**/.ssh/**", "folder": "/f", "pattern": "x"]
            let arguments = try rg.arguments(
                for: given.filter { key, _ in rg.parameters.contains { $0.name == key } },
                home: home
            )
            // The exclusions come after the caller's glob, and rg's later glob wins.
            let callerGlob = try XCTUnwrap(arguments.firstIndex(of: "**/.ssh/**"))
            let exclusion = try XCTUnwrap(arguments.firstIndex(of: "!.ssh"))
            XCTAssertLessThan(callerGlob, exclusion)
            XCTAssertEqual(arguments[exclusion - 1], "--iglob")
            for glob in TerminalCatalog.credentialGlobs { XCTAssertTrue(arguments.contains("!" + glob), glob) }
            // A glob of the caller's after the exclusions isn't a read-only run.
            var later = arguments
            later.insert(contentsOf: ["--glob", ".ssh/**"], at: try XCTUnwrap(later.firstIndex(of: "--")))
            XCTAssertFalse(rg.produces(later, home: home))
        }
        let fd = try TerminalCommand(
            try XCTUnwrap(TerminalCatalog.entries.first { $0.program == "fd" }?.readOnlyCommands.first)
        )
        let found = try fd.arguments(for: ["pattern": "x", "folder": "/f"], home: home)
        for glob in TerminalCatalog.credentialGlobs + ["Keychains"] {
            let index = try XCTUnwrap(found.firstIndex(of: glob), glob)
            XCTAssertEqual(found[index - 1], "--exclude", glob)
        }
    }

    func testTheGitHistoryCommandOverridesWhatARepositoryCanRun() throws {
        let git = try XCTUnwrap(TerminalCatalog.entries.first { $0.program == "git" })
        // Status and diff read the working tree, where a repository's filters run, so they ask.
        XCTAssertEqual(git.readOnlyCommands, [TerminalCatalog.gitLog])
        let log = try TerminalCommand(TerminalCatalog.gitLog)
        let arguments = try log.arguments(for: ["repo": "/r", "count": 3, "paths": ["a"]], home: "/h")
        let subcommand = try XCTUnwrap(arguments.firstIndex(of: "log"))
        let global = Array(arguments[..<subcommand])
        for setting in [
            "core.fsmonitor=false", "core.hooksPath=/dev/null", "core.pager=cat", "core.sshCommand=false",
            "protocol.allow=never", "log.showSignature=false", "gpg.program=false", "gpg.ssh.program=false",
            "gpg.x509.program=false",
        ] {
            let index = try XCTUnwrap(global.firstIndex(of: setting), setting)
            XCTAssertEqual(global[index - 1], "-c", setting)
        }
        for option in [
            "--no-pager", "--no-lazy-fetch", "--attr-source=4b825dc642cb6eb9a060e54bf8d69288fbee4904",
            "--git-dir=.git", "--work-tree=.",
        ] {
            XCTAssertTrue(global.contains(option), option)
        }
        XCTAssertEqual(Array(global.suffix(4)), ["-C", "/r", "--git-dir=.git", "--work-tree=."])
        XCTAssertEqual(
            Array(arguments[subcommand...]),
            ["log", "--oneline", "--no-show-signature", "--no-ext-diff", "--no-textconv", "-n", "3", "--", "a"]
        )
        XCTAssertEqual(TerminalCatalog.gitEnvironment["GIT_CONFIG_NOSYSTEM"], "1")
        XCTAssertEqual(TerminalCatalog.gitEnvironment["GIT_TERMINAL_PROMPT"], "0")

        // Copies saved by an earlier version, which had none of this, no longer run without asking.
        var saved = git.definition(programPath: "/usr/bin/git")
        saved.readOnlyCommands = [
            "git --no-optional-locks -C {repo} status --short --branch",
            "git --no-pager -C {repo} log --oneline [-n {count:integer}] [-- {paths...}]",
        ]
        XCTAssertEqual(saved.allReadOnlyCommands(for: try TerminalCommand(saved.command)), [TerminalCatalog.gitLog])
    }

    func testXcodebuildUsesOnlyApplesCopyAndFfmpegUsesVideoToolbox() throws {
        let xcodebuild = try XCTUnwrap(TerminalCatalog.entries.first { $0.title == "xcodebuild" })
        XCTAssertEqual(xcodebuild.program, "/usr/bin/xcodebuild")
        XCTAssertEqual(Set(xcodebuild.templates.map(\.name)).count, 4)
        for template in xcodebuild.templates { XCTAssertTrue(template.command.hasPrefix("/usr/bin/xcodebuild ")) }
        let ffmpeg = try XCTUnwrap(TerminalCatalog.entries.first { $0.program == "ffmpeg" })
        let video = ffmpeg.templates.filter { $0.command.contains("-c:v") }
        XCTAssertEqual(video.count, 2)
        for template in video { XCTAssertTrue(template.command.contains("_videotoolbox"), template.name) }
    }

    func testDiscoveryOffersOnlyWhatIsInstalled() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("catalog-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (name, mode) in [("rg", 0o755), ("jq", 0o755), ("fd", 0o644), ("git", 0o755)] {
            let url = directory.appendingPathComponent(name)
            try Data().write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
        let root = directory.path
        let suggestions = await TerminalDiscovery.discover(
            locate: { program in
                let path = "\(root)/\((program as NSString).lastPathComponent)"
                return FileManager.default.isExecutableFile(atPath: path) ? path : nil
            },
            // A stand-in that only asks for developer tools fails to print a version.
            version: { path, _ in path.hasSuffix("/git") ? nil : "v1" }
        )
        // In the catalog's order: not-executable fd and the stand-in git are left out.
        XCTAssertEqual(suggestions.map(\.entry.title), ["ripgrep (rg)", "jq"])
        XCTAssertEqual(suggestions.map(\.version), ["v1", "v1"])
        XCTAssertEqual(suggestions.first?.path, "\(root)/rg")
    }

    func testAProgramWithAToolIsNotOfferedAgain() throws {
        let entry = try XCTUnwrap(TerminalCatalog.entries.first { $0.program == "rg" })
        let suggestion = TerminalSuggestion(entry: entry, path: "/opt/homebrew/bin/rg", version: nil)
        XCTAssertFalse(TerminalDiscovery.isAdded(suggestion, given: []))
        XCTAssertTrue(TerminalDiscovery.isAdded(suggestion, given: [entry.definition(programPath: suggestion.path)]))
        let byPath = TerminalToolDefinition(name: "mine", command: "rg {pattern}", programPath: suggestion.path)
        XCTAssertTrue(TerminalDiscovery.isAdded(suggestion, given: [byPath]))
        let other = TerminalToolDefinition(name: "mine", command: "fd {pattern}", programPath: "/opt/homebrew/bin/fd")
        XCTAssertFalse(TerminalDiscovery.isAdded(suggestion, given: [other]))
    }

    func testVersionLineTakesTheFirstLine() {
        XCTAssertEqual(
            TerminalDiscovery.versionLine(from: "\nffmpeg version 9.1 Copyright\nbuilt with\n"),
            "ffmpeg version 9.1 Copyright"
        )
        XCTAssertNil(TerminalDiscovery.versionLine(from: " \n"))
    }
}

final class TerminalDiscoverToolTests: XCTestCase {
    /// A Mac with some programs installed, answering as iMCP+ Helper does.
    private actor Mac {
        var installed: [String: String]
        var unreachable = false
        private(set) var resolves = 0

        init(_ installed: [String: String]) { self.installed = installed }

        func setUnreachable() { unreachable = true }
        func install(_ program: String, at path: String) { installed[program] = path }
        func setListed(_ programs: [TerminalListedProgram]) { listed = programs }
        private var listed: [TerminalListedProgram] = []

        func answer(_ request: TerminalRequest) throws -> TerminalResponse {
            if unreachable { throw TerminalError("The connection failed.") }
            if request.operation == .list { return TerminalResponse(programs: listed) }
            if request.operation == .resolve {
                resolves += 1
                let path = request.program.hasPrefix("/") ? request.program : installed[request.program]
                if let path, request.program.hasPrefix("/") ? installed.values.contains(path) : true {
                    return TerminalResponse(path: path)
                }
                return TerminalResponse(error: "iMCP+ Helper found no program named \(request.program).")
            }
            return TerminalResponse(
                result: TerminalResult(
                    exitCode: 0,
                    output: "\(request.program) 1.0\nmore",
                    errorOutput: "",
                    truncated: false,
                    timedOut: false
                )
            )
        }
    }

    private final class Confirmer: OutboundConfirming, @unchecked Sendable {
        var answer = OutboundConfirmationAnswer.approved
        private(set) var requests: [OutboundConfirmationRequest] = []

        func confirm(_ request: OutboundConfirmationRequest) async -> OutboundConfirmationAnswer {
            requests.append(request)
            return answer
        }
    }

    private func makeService(
        mac: Mac,
        saved: [TerminalToolDefinition] = [],
        confirmer: Confirmer = Confirmer()
    ) throws -> TerminalService {
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "TerminalDiscoverTests.\(UUID().uuidString)"))
        let store = TerminalToolStore(defaults: defaults)
        for definition in saved { try store.save(definition) }
        return TerminalService(
            store: store,
            transport: { try await mac.answer($0) },
            confirmer: confirmer,
            home: "/Users/someone"
        )
    }

    private func call(_ service: TerminalService, _ name: String, _ values: [String: Value] = [:]) async throws
        -> [String: Value]
    {
        let tool = try XCTUnwrap(service.tools.first { $0.name == name })
        let value = try await tool.callAsFunction(values)
        return try XCTUnwrap(value.objectValue)
    }

    private func program(_ result: [String: Value], _ name: String) -> [String: Value]? {
        result["found"]?.arrayValue?.compactMap(\.objectValue).first { $0["program"]?.stringValue == name }
    }

    // MARK: - terminal_discover

    func testDiscoverListsFoundProgramsAndMarksAddedOnes() async throws {
        let mac = Mac(["rg": "/opt/homebrew/bin/rg", "ffmpeg": "/opt/homebrew/bin/ffmpeg"])
        let rg = try XCTUnwrap(TerminalCatalog.entries.first { $0.program == "rg" })
        let added = rg.definition(programPath: "/opt/homebrew/bin/rg")
        let service = try makeService(mac: mac, saved: [added])

        let result = try await call(service, "terminal_discover")
        XCTAssertEqual(result["found"]?.arrayValue?.count, 2)
        XCTAssertEqual(result["from_last_scan"], false)
        let found = try XCTUnwrap(program(result, "rg"))
        XCTAssertEqual(found["path"], "/opt/homebrew/bin/rg")
        XCTAssertEqual(found["version"], "/opt/homebrew/bin/rg 1.0")
        XCTAssertEqual(found["catalog_name"], "rg")
        XCTAssertEqual(found["tool_name"], "terminal_rg")
        XCTAssertEqual(found["command"]?.stringValue, "rg {args...}")
        XCTAssertEqual(found["already_added"], true)
        XCTAssertEqual(program(result, "ffmpeg")?["already_added"], false)
        let uses = try XCTUnwrap(found["common_uses"]?.arrayValue?.compactMap(\.objectValue))
        XCTAssertEqual(uses.count, rg.templates.count)
        XCTAssertTrue(uses.allSatisfy { $0["runs_without_asking"] == true })
        XCTAssertNotNil(found["description"]?.stringValue)
        XCTAssertNil(program(result, "jq"))
        XCTAssertTrue(result["not_found"]?.arrayValue?.contains("jq") ?? false)
    }

    func testDiscoverReusesTheLastScanUnlessToldToRefresh() async throws {
        let mac = Mac(["rg": "/opt/homebrew/bin/rg"])
        let service = try makeService(mac: mac)
        _ = try await call(service, "terminal_discover")
        let first = await mac.resolves
        XCTAssertEqual(first, TerminalCatalog.entries.count)

        let again = try await call(service, "terminal_discover")
        XCTAssertEqual(again["from_last_scan"], true)
        let second = await mac.resolves
        XCTAssertEqual(second, first)

        let refreshed = try await call(service, "terminal_discover", ["refresh": true])
        XCTAssertEqual(refreshed["from_last_scan"], false)
        let third = await mac.resolves
        XCTAssertEqual(third, first * 2)

        do {
            _ = try await call(service, "terminal_discover", ["refresh": "yes"])
            XCTFail("A refresh that isn't true or false must fail.")
        } catch let error as TerminalError {
            XCTAssertEqual(error.message, "refresh must be true or false.")
        }
    }

    func testOnlyAProgramThatAppearsAfterTheFirstScanIsNew() async throws {
        let mac = Mac(["rg": "/opt/homebrew/bin/rg"])
        let service = try makeService(mac: mac)
        let first = try await call(service, "terminal_discover")
        XCTAssertEqual(program(first, "rg")?["is_new"], false, "The first scan has nothing to compare with.")

        await mac.install("jq", at: "/opt/homebrew/bin/jq")
        let second = try await call(service, "terminal_discover", ["refresh": true])
        XCTAssertEqual(program(second, "jq")?["is_new"], true)
        XCTAssertEqual(program(second, "rg")?["is_new"], false)

        let third = try await call(service, "terminal_discover", ["refresh": true])
        XCTAssertEqual(program(third, "jq")?["is_new"], false)
    }

    func testAnUnreachableHelperIsAnErrorNotAnEmptyList() async throws {
        let mac = Mac([:])
        await mac.setUnreachable()
        let service = try makeService(mac: mac)
        do {
            _ = try await call(service, "terminal_discover")
            XCTFail("Discovery must say that the helper can't be reached.")
        } catch let error as TerminalError {
            XCTAssertTrue(error.message.contains("couldn't reach iMCP+ Helper"), error.message)
        }
        let none = Mac([:])
        let empty = try await call(try makeService(mac: none), "terminal_discover")
        XCTAssertEqual(empty["found"]?.arrayValue?.count, 0)
    }

    // MARK: - Other command-line tools

    func testListingKeepsOnlyRunnableProgramsOnceEach() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("list-\(UUID().uuidString)")
        let first = root.appendingPathComponent("a"), second = root.appendingPathComponent("b")
        try FileManager.default.createDirectory(
            at: first.appendingPathComponent("folder"),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func make(_ name: String, in folder: URL, data: Data, mode: Int = 0o755) throws {
            let url = folder.appendingPathComponent(name)
            try data.write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
        let machO = try Data(contentsOf: URL(fileURLWithPath: "/usr/bin/sips"))
        try make("tool-a", in: first, data: machO)
        try make("tool-b", in: first, data: Data("#!/bin/sh\necho hi\n".utf8))
        try make("notes", in: first, data: Data("plain text".utf8))
        try make("locked", in: first, data: machO, mode: 0o644)
        try make(".hidden", in: first, data: machO)
        try make("tool-a", in: second, data: Data("#!/bin/sh\n".utf8))
        try make("tool-c", in: second, data: machO)
        try FileManager.default.createSymbolicLink(
            atPath: first.appendingPathComponent("zz-alias").path,
            withDestinationPath: first.appendingPathComponent("tool-a").path
        )
        try FileManager.default.createSymbolicLink(
            atPath: first.appendingPathComponent("zz-shell").path,
            withDestinationPath: "/bin/sh"
        )

        let listed = TerminalRunner().listPrograms(in: [first.path, second.path])
        XCTAssertEqual(listed.map(\.name), ["tool-a", "tool-b", "tool-c"])
        XCTAssertEqual(listed.map(\.isScript), [false, true, false])
        XCTAssertEqual(listed.first?.path, first.appendingPathComponent("tool-a").path)
    }

    func testTheHelperListsTheToolFoldersButNotUsrBin() {
        let folders = TerminalRunner(home: "/Users/someone").listingFolders
        for folder in ["/opt/homebrew/bin", "/usr/local/bin", "/Users/someone/.local/bin"] {
            XCTAssertTrue(folders.contains(folder), folder)
        }
        XCTAssertFalse(folders.contains("/usr/bin"))
        XCTAssertFalse(folders.contains("/bin"))
    }

    func testOtherToolsSkipCatalogProgramsAndAreNeverRun() throws {
        let rg = TerminalListedProgram(name: "rg", path: "/opt/homebrew/bin/rg", isScript: false)
        let listed = [
            rg,
            TerminalListedProgram(name: "launcher.sh", path: "/x/launcher.sh", isScript: true),
            TerminalListedProgram(name: "jconsole", path: "/opt/homebrew/bin/jconsole", isScript: false),
        ]
        let entry = try XCTUnwrap(TerminalCatalog.entries.first { $0.program == "rg" })
        let found = [TerminalSuggestion(entry: entry, path: rg.path, version: nil)]
        // `others` takes no way to run a program, so listing can't open one.
        let others = TerminalDiscovery.others(from: listed, excluding: found)
        XCTAssertEqual(
            others.map(\TerminalOtherTool.name),
            ["launcher.sh", "jconsole"],
            "rg is a catalog tool, so it isn't listed again."
        )
    }

    func testAnOtherToolGetsAGenericAskingCommandOnlyIfItsPathIsPlain() throws {
        let tool = TerminalOtherTool(name: "Tokei.v2", path: "/opt/homebrew/bin/tokei", isScript: false)
        let template = try XCTUnwrap(tool.template)
        XCTAssertEqual(template.name, "tokei_v2")
        XCTAssertEqual(template.command, "/opt/homebrew/bin/tokei {args...}")
        XCTAssertFalse(template.isReadOnly)
        let definition = template.definition(programPath: tool.path)
        XCTAssertNoThrow(try definition.validate(against: []))
        XCTAssertNil(TerminalOtherTool(name: "a", path: "/Users/x y/bin/a", isScript: false).template)
        XCTAssertNil(TerminalOtherTool(name: "add_tool", path: "/x/add_tool", isScript: false).template)
        XCTAssertTrue(TerminalDiscovery.isAdded(tool, given: [definition]))
        XCTAssertFalse(TerminalDiscovery.isAdded(tool, given: []))
    }

    func testDiscoverReturnsCatalogToolsFirstAndOtherToolsAfter() async throws {
        let mac = Mac(["rg": "/opt/homebrew/bin/rg"])
        await mac.setListed([
            TerminalListedProgram(name: "rg", path: "/opt/homebrew/bin/rg", isScript: false),
            TerminalListedProgram(name: "tokei", path: "/opt/homebrew/bin/tokei", isScript: false),
            TerminalListedProgram(name: "mine", path: "/Users/someone/.local/bin/mine", isScript: true),
        ])
        let added = TerminalToolDefinition(
            name: "mine",
            summary: "x",
            command: "/Users/someone/.local/bin/mine {args...}",
            programPath: "/Users/someone/.local/bin/mine"
        )
        let service = try makeService(mac: mac, saved: [added])
        let first = try await call(service, "terminal_discover")
        XCTAssertEqual(first["found"]?.arrayValue?.count, 1)
        let others = try XCTUnwrap(first["other_tools"]?.arrayValue?.compactMap(\.objectValue))
        XCTAssertEqual(others.compactMap { $0["name"]?.stringValue }, ["tokei", "mine"])
        let tokei = others[0]
        XCTAssertNil(tokei["version"], "A tool outside the catalog is never run.")
        XCTAssertEqual(tokei["command"], "/opt/homebrew/bin/tokei {args...}")
        XCTAssertEqual(tokei["suggested_name"], "tokei")
        XCTAssertEqual(tokei["already_added"], false)
        XCTAssertEqual(tokei["is_new"], false, "The first scan has nothing to compare with.")
        XCTAssertEqual(others[1]["already_added"], true)
        XCTAssertNil(others[1]["version"], "A script isn't run.")

        await mac.setListed([
            TerminalListedProgram(name: "tokei", path: "/opt/homebrew/bin/tokei", isScript: false),
            TerminalListedProgram(name: "newbie", path: "/opt/homebrew/bin/newbie", isScript: false),
        ])
        let second = try await call(service, "terminal_discover", ["refresh": true])
        let names = Dictionary(
            uniqueKeysWithValues: try XCTUnwrap(second["other_tools"]?.arrayValue?.compactMap(\.objectValue))
                .map { ($0["name"]?.stringValue ?? "", $0["is_new"]) }
        )
        XCTAssertEqual(names["newbie"], true)
        XCTAssertEqual(names["tokei"], false)
    }

    // MARK: - On this Mac

    func testTheHelperSearchesTheUsualFolders() {
        let paths = TerminalRunner(home: "/Users/someone").searchPath
        for folder in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/Users/someone/.local/bin"] {
            XCTAssertTrue(paths.contains(folder), folder)
        }
    }

    func testDiscoveryWorksEndToEndWithTheRealRunner() async throws {
        let runner = TerminalRunner()
        let service = try makeService(mac: Mac([:]))
        let live = TerminalService(
            store: service.store,
            // Listing is left out: it would run `--version` on whatever is installed on the machine that tests.
            transport: { $0.operation == .list ? TerminalResponse(programs: []) : await runner.perform($0) },
            confirmer: Confirmer(),
            home: NSHomeDirectory()
        )
        let result = try await call(live, "terminal_discover")
        // Apple's own tools are on every Mac.
        let sips = try XCTUnwrap(program(result, "/usr/bin/sips"))
        XCTAssertEqual(sips["path"], "/usr/bin/sips")
        XCTAssertEqual(sips["tool_name"], "terminal_sips")
        XCTAssertEqual(sips["common_uses"]?.arrayValue?.count, 3)
    }
}

final class TerminalPathScopeTests: XCTestCase {
    func testOnlyPathsThatResolveInsideASharedFolderCount() throws {
        let manager = FileManager.default
        let base = manager.temporaryDirectory.appendingPathComponent("TerminalScope-\(UUID().uuidString)")
        try manager.createDirectory(at: base, withIntermediateDirectories: true)
        addTeardownBlock { try? manager.removeItem(at: base) }
        let top = try XCTUnwrap(FilesAccess.realPath(base.path))
        let shared = top + "/shared"
        for folder in [shared + "/sub", shared + "/.ssh", top + "/shared2", top + "/outside"] {
            try manager.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        for file in [
            shared + "/a.txt", shared + "/.ssh/id", shared + "/concat:a.txt", top + "/shared2/b", top + "/outside/b",
        ] {
            manager.createFile(atPath: file, contents: Data())
        }
        try manager.createSymbolicLink(atPath: shared + "/link", withDestinationPath: top + "/outside/b")
        let roots = [FilesRoot(name: "Shared", url: URL(fileURLWithPath: shared))]
        func allows(_ path: String, from folder: String = "/", home: String = "/Users/someone") -> Bool {
            TerminalPathScope.allows(path, workingDirectory: folder, roots: roots, home: home)
        }

        XCTAssertTrue(allows(shared + "/a.txt"))
        XCTAssertTrue(allows("a.txt", from: shared), "A relative path starts in the working folder.")
        XCTAssertTrue(allows(shared + "/sub"))
        XCTAssertFalse(allows(top + "/outside/b"))
        XCTAssertFalse(allows(shared + "/link"), "A link is followed to where it points.")
        XCTAssertFalse(allows(shared + "/../outside/b"))
        XCTAssertFalse(allows(top + "/shared2/b"), "A folder whose name starts the same isn't inside.")
        XCTAssertFalse(allows(shared + "/missing"))
        XCTAssertFalse(allows("a.txt", from: top))
        XCTAssertFalse(allows(shared + "/.ssh/id"), "Credentials stay out, even in a shared folder.")
        XCTAssertFalse(allows(shared, home: shared), "A folder that holds the home folder's .ssh stays out.")
        XCTAssertTrue(allows(shared + "/sub", home: shared))
        XCTAssertTrue(allows(shared + "/concat:a.txt"))
        XCTAssertFalse(allows("concat:a.txt", from: shared), "A value with a scheme isn't a local path.")
        for url in ["https://example.com/a", "file:///etc/hosts", "concat:a.txt|b"] {
            XCTAssertFalse(allows(url, from: shared), url)
        }
        XCTAssertFalse(TerminalPathScope.allows(shared + "/a.txt", workingDirectory: "/", roots: [], home: "/h"))
    }

    func testGitAlternatesResolvesRelativeDashCAgainstWorkingDirectory() throws {
        let manager = FileManager.default
        let base = manager.temporaryDirectory.appendingPathComponent("TerminalGitAlt-\(UUID().uuidString)")
        try manager.createDirectory(at: base, withIntermediateDirectories: true)
        addTeardownBlock { try? manager.removeItem(at: base) }
        let top = try XCTUnwrap(FilesAccess.realPath(base.path))
        let shared = top + "/shared"
        let outside = top + "/outside/objects"
        let infoDir = shared + "/repo/.git/objects/info"
        try manager.createDirectory(atPath: infoDir, withIntermediateDirectories: true)
        try manager.createDirectory(atPath: outside, withIntermediateDirectories: true)
        try "\(outside)\n".write(toFile: infoDir + "/alternates", atomically: true, encoding: .utf8)

        let allowed = TerminalService.gitAlternatesStayInside(
            program: "/usr/bin/git",
            workingDirectory: shared,
            arguments: ["-C", "repo", "log", "-n", "1"],
            isInside: { $0 == shared || $0.hasPrefix(shared + "/") }
        )
        XCTAssertFalse(allowed, "Relative -C repo must resolve against workingDirectory, not process CWD.")
    }

    func testGitRunsThatReadAnotherRepositoryAreNotReadOnly() throws {
        let manager = FileManager.default
        let base = manager.temporaryDirectory.appendingPathComponent("TerminalGitCommon-\(UUID().uuidString)")
        try manager.createDirectory(at: base, withIntermediateDirectories: true)
        addTeardownBlock { try? manager.removeItem(at: base) }
        let top = try XCTUnwrap(FilesAccess.realPath(base.path))
        let shared = top + "/shared"
        let git = shared + "/repo/.git"
        for path in [git + "/objects/info", shared + "/store/info", top + "/private/.git/objects"] {
            try manager.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        func isAllowed() -> Bool {
            TerminalService.gitAlternatesStayInside(
                program: "/usr/bin/git",
                workingDirectory: shared + "/repo",
                arguments: ["log"],
                isInside: { path in
                    let real = FilesAccess.realPath(path) ?? path
                    return real == shared || real.hasPrefix(shared + "/")
                }
            )
        }
        XCTAssertTrue(isAllowed())

        try "\(top)/private/.git\n".write(toFile: git + "/commondir", atomically: true, encoding: .utf8)
        XCTAssertFalse(isAllowed(), "commondir takes the history from another repository.")
        try manager.removeItem(atPath: git + "/commondir")

        // An alternate inside that names one outside.
        try "\(shared)/store\n".write(toFile: git + "/objects/info/alternates", atomically: true, encoding: .utf8)
        XCTAssertTrue(isAllowed())
        let next = shared + "/store/info/alternates"
        try "\(top)/private/.git/objects\n".write(toFile: next, atomically: true, encoding: .utf8)
        XCTAssertFalse(isAllowed())
        try manager.removeItem(atPath: next)

        let pack = git + "/objects/pack"
        try manager.createSymbolicLink(atPath: pack, withDestinationPath: top + "/private/.git/objects")
        XCTAssertFalse(isAllowed())
    }
}
