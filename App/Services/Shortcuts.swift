import Foundation
import JSONSchema
import OSLog

private let log = Logger.service("shortcuts")

final class ShortcutsService: Service {
    static let shared = ShortcutsService()

    private let shortcutsPath = "/usr/bin/shortcuts"
    private let executionTimeout: Duration = .seconds(300)
    /// For the commands that only list shortcuts or open one.
    private let commandTimeout: Duration = .seconds(30)
    /// Asks the person before each run.
    private let confirmer: any OutboundConfirming

    init(confirmer: any OutboundConfirming = MacOutboundConfirmer()) {
        self.confirmer = confirmer
    }

    var tools: [Tool] {
        Tool(
            name: "shortcuts_list",
            description:
                "List the shortcuts on this Mac, or only those in one folder. Use shortcuts_folders to find folder names",
            inputSchema: .object(
                properties: [
                    "folder": .string(
                        description:
                            "Optional folder name or identifier. Use \"none\" for shortcuts that are not in a folder"
                    )
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Shortcuts",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try await self.listShortcuts(folder: arguments["folder"]?.stringValue)
        }

        Tool(
            name: "shortcuts_folders",
            description: "List the folders in the Shortcuts app, with their identifiers",
            inputSchema: .object(
                properties: [:],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Shortcut Folders",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { _ in
            try await self.listFolders()
        }

        Tool(
            name: "shortcuts_view",
            description: "Open a shortcut in the Shortcuts editor and bring Shortcuts to the front",
            inputSchema: .object(
                properties: [
                    "name": .string(description: "The name of the shortcut to open")
                ],
                required: ["name"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "View Shortcut",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            guard let name = arguments["name"]?.stringValue, !name.isEmpty else {
                throw ShortcutsCreateError.invalid("name is required")
            }
            return try await self.viewShortcut(name: name)
        }

        Tool(
            name: ShortcutsCreate.toolName,
            description: Self.createDescription,
            inputSchema: .object(
                properties: [
                    "name": .string(
                        description:
                            "The new shortcut's name, up to \(ShortcutsCreate.maximumNameLength) characters"
                    ),
                    "color": .string(
                        description:
                            "Optional icon color: \(ShortcutsCreate.colors.keys.sorted().joined(separator: ", "))"
                    ),
                    "glyph": .integer(
                        description: "Optional icon glyph number. Leave it out for the default icon",
                        minimum: 0,
                        maximum: 65_535
                    ),
                    "actions": .array(
                        description: "The shortcut's steps, in order",
                        items: .object(
                            properties: [
                                "identifier": .string(
                                    description: "The full action identifier, such as is.workflow.actions.gettext"
                                ),
                                "parameters": .object(
                                    description:
                                        "Optional action parameters, such as {\"WFTextActionText\": \"Hello\"}",
                                    additionalProperties: true
                                ),
                            ],
                            required: ["identifier"],
                            additionalProperties: false
                        ),
                        minItems: 1,
                        maxItems: ShortcutsCreate.maximumActions
                    ),
                ],
                required: ["name", "actions"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Create Shortcut",
                destructiveHint: false,
                idempotentHint: false,
                openWorldHint: false
            )
        ) { arguments in
            guard let name = arguments["name"]?.stringValue else {
                throw ShortcutsCreateError.invalid("name is required")
            }
            return try await self.createShortcut(
                name: try ShortcutsCreate.validatedName(name),
                actions: try ShortcutsCreate.validatedActions(from: arguments["actions"]),
                color: try ShortcutsCreate.validatedColor(arguments["color"]?.stringValue),
                glyph: try ShortcutsCreate.validatedGlyph(arguments["glyph"]?.intValue)
            )
        }

        Tool(
            name: "shortcuts_run",
            description:
                "Run a shortcut by name, optionally with text input. The person approves each run in a window on the Mac.",
            inputSchema: .object(
                properties: [
                    "name": .string(
                        description: "The name of the shortcut to run"
                    ),
                    "input": .string(
                        description: "Optional text input to pass to the shortcut"
                    ),
                ],
                required: ["name"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Run Shortcut",
                destructiveHint: true,
                openWorldHint: true
            )
        ) { arguments in
            guard case let .string(name) = arguments["name"] else {
                throw NSError(
                    domain: "ShortcutsError",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Shortcut name is required"]
                )
            }

            let input = arguments["input"]?.stringValue

            return try await ShortcutRunConfirmation.approve(
                ShortcutRunConfirmation.request(name: name, input: input, clientName: ToolCallContext.clientName),
                confirmer: self.confirmer,
                areWritesEnabled: { self.areWritesEnabled() }
            ) {
                try await self.runShortcut(name: name, input: input)
            }
        }
    }

    // MARK: - Private Implementation

    private static let createDescription =
        "Start creating a shortcut. iMCP+ opens it in Shortcuts, which shows its Add Shortcut sheet. The shortcut is not added until the person clicks Add Shortcut there, so tell them to confirm it. Each action receives the previous action's output. Apple doesn't document the actions, so keep a first shortcut simple and open it with shortcuts_view to check it. Common actions, with their parameters in parentheses, each starting with is.workflow.actions.: gettext (WFTextActionText), showresult (Text), alert (WFAlertActionTitle, WFAlertActionMessage), notification (WFNotificationActionTitle, WFNotificationActionBody), url (WFURLActionURL), openurl, openapp (WFAppIdentifier), speaktext (WFText), wait (WFDelayTime), ask (WFAskActionPrompt), getclipboard, setclipboard, comment (WFCommentActionText)."

    private func runCLI(_ arguments: [String]) async throws -> ProcessOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shortcutsPath)
        process.arguments = arguments

        let standardOutput: ProcessOutput
        let standardError: ProcessOutput
        do {
            (standardOutput, standardError) = try await process.runReadingOutput(timeout: commandTimeout)
        } catch let error as CancellationError {
            throw error
        } catch is ProcessTimeoutError {
            log.error("shortcuts \(arguments[0]) timed out")
            throw NSError(
                domain: "ShortcutsError",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "shortcuts \(arguments[0]) timed out after 30 seconds"]
            )
        } catch {
            log.error("Failed to run shortcuts command: \(error.localizedDescription, privacy: .private)")
            throw NSError(
                domain: "ShortcutsError",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey: "Failed to run shortcuts command: \(error.localizedDescription)"
                ]
            )
        }

        guard process.terminationStatus == 0 else {
            let errorMessage = standardError.message
            log.error(
                "shortcuts \(arguments[0]) failed with status \(process.terminationStatus): \(errorMessage, privacy: .private)"
            )
            throw NSError(
                domain: "ShortcutsError",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "shortcuts \(arguments[0]) failed: \(errorMessage)"]
            )
        }

        return standardOutput
    }

    /// Runs `shortcuts list` with `arguments`, and returns what it lists.
    private func runList(_ arguments: [String]) async throws -> String {
        let output = try await runCLI(["list"] + arguments)
        // Part of a list looks the same as a whole one, so don't return it.
        guard output.isComplete else {
            log.error("shortcuts list exited, but its output is incomplete")
            throw NSError(
                domain: "ShortcutsError",
                code: 7,
                userInfo: [
                    NSLocalizedDescriptionKey: "The list of shortcuts is incomplete, because its output was cut off"
                ]
            )
        }
        return String(data: output.data, encoding: .utf8) ?? ""
    }

    private func listShortcuts(folder: String?) async throws -> Value {
        var arguments: [String] = []
        if let folder, !folder.isEmpty { arguments += ["--folder-name", folder] }
        let output = try await runList(arguments)

        let shortcuts =
            output
            .split(separator: "\n")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        log.info("Found \(shortcuts.count) shortcuts")

        return .array(shortcuts.map { .string($0) })
    }

    private func listFolders() async throws -> Value {
        let output = try await runList(["--folders", "--show-identifiers"])
        return .array(
            ShortcutsListParsing.entries(from: output).map { entry in
                var object: [String: Value] = ["name": .string(entry.name)]
                if let identifier = entry.identifier { object["identifier"] = .string(identifier) }
                return .object(object)
            }
        )
    }

    private func validateShortcutName(_ name: String) throws {
        guard !name.isEmpty, !name.hasPrefix("-") else {
            throw NSError(
                domain: "ShortcutsError",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Shortcut name must not be empty or start with '-'."]
            )
        }
    }

    private func viewShortcut(name: String) async throws -> Value {
        try validateShortcutName(name)
        _ = try await runCLI(["view", name])
        return .object(["opened": .bool(true), "shortcut": .string(name)])
    }

    private func createShortcut(
        name: String,
        actions: [ShortcutAction],
        color: Int64?,
        glyph: Int?
    ) async throws -> Value {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "iMCP-shortcuts",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let importer = ShortcutsImporter(steps: SystemShortcutsImportSteps(), directory: directory)
        return try await importer.importShortcut(name: name, actions: actions, color: color, glyph: glyph)
    }

    private func runShortcut(name: String, input: String?) async throws -> Value {
        try validateShortcutName(name)
        log.info("Running shortcut: \(name, privacy: .private)")

        let tempDir = FileManager.default.temporaryDirectory
        let outputFileURL = tempDir.appendingPathComponent("shortcut_output_\(UUID().uuidString).txt")

        var arguments = ["run", name, "--output-path", outputFileURL.path]
        var inputFileURL: URL?

        if let input = input {
            let inputURL = tempDir.appendingPathComponent("shortcut_input_\(UUID().uuidString).txt")
            try input.write(to: inputURL, atomically: true, encoding: .utf8)
            arguments.append(contentsOf: ["--input-path", inputURL.path])
            inputFileURL = inputURL
        }

        defer {
            if let inputURL = inputFileURL {
                try? FileManager.default.removeItem(at: inputURL)
            }
            try? FileManager.default.removeItem(at: outputFileURL)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: shortcutsPath)
        process.arguments = arguments

        // Writing the input file is the last step before the launch; a call cancelled by then runs nothing.
        try Task.checkCancellation()

        let standardError: ProcessOutput
        do {
            standardError = try await process.runReadingError(timeout: executionTimeout)
        } catch is ProcessTimeoutError {
            log.error("Shortcut '\(name, privacy: .private)' timed out")
            throw NSError(
                domain: "ShortcutsError",
                code: 6,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Shortcut '\(name)' timed out after 5 minutes"
                ]
            )
        } catch let error as CancellationError {
            log.notice("Stopped shortcut '\(name, privacy: .private)', because its call was cancelled")
            throw error
        } catch {
            log.error(
                "Failed to run shortcut '\(name, privacy: .private)': \(error.localizedDescription, privacy: .private)"
            )
            throw error
        }

        guard process.terminationStatus == 0 else {
            let errorMessage = standardError.message
            log.error(
                "Shortcut '\(name, privacy: .private)' failed with status \(process.terminationStatus): \(errorMessage, privacy: .private)"
            )
            throw NSError(
                domain: "ShortcutsError",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Shortcut '\(name)' failed: \(errorMessage)"]
            )
        }

        var output: String?
        if FileManager.default.fileExists(atPath: outputFileURL.path) {
            let maxOutputBytes = 4 * 1024 * 1024
            if let handle = try? FileHandle(forReadingFrom: outputFileURL) {
                defer { try? handle.close() }
                if let data = try? handle.read(upToCount: maxOutputBytes + 1) {
                    let truncated = data.count > maxOutputBytes
                    let slice = truncated ? data.prefix(maxOutputBytes) : data
                    var text = String(decoding: slice, as: UTF8.self)
                    if truncated { text += "\n… (output truncated at 4 MiB)" }
                    output = text
                }
            }
        }

        log.info("Shortcut '\(name, privacy: .private)' completed successfully")

        if let output = output, !output.isEmpty {
            return .object([
                "success": .bool(true),
                "shortcut": .string(name),
                "output": .string(output),
            ])
        }

        return .object([
            "success": .bool(true),
            "shortcut": .string(name),
        ])
    }
}
