import Foundation
import JSONSchema
import MCP
import OSLog
import Ontology
import os

private let log = Logger.server

public struct Tool: Sendable {
    let name: String
    let description: String
    let inputSchema: JSONSchema
    /// The schema as clients get it, when it comes from elsewhere and `inputSchema` can't hold all of it.
    let rawInputSchema: Value?
    let annotations: MCP.Tool.Annotations
    /// The `_meta` that clients get with the tool, such as the widget that shows its results.
    let meta: [String: Value]?
    private let cachedInputSchema = OSAllocatedUnfairLock<Value?>(initialState: nil)
    private let implementation: @Sendable ([String: Value]) async throws -> Value

    public init<T: Encodable>(
        name: String,
        description: String,
        inputSchema: JSONSchema,
        rawInputSchema: Value? = nil,
        annotations: MCP.Tool.Annotations,
        meta: [String: Value]? = nil,
        implementation: @Sendable @escaping ([String: Value]) async throws -> T
    ) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.rawInputSchema = rawInputSchema
        self.annotations = annotations
        self.meta = meta
        self.implementation = { input in
            let result = try await implementation(input)

            let encoder = JSONEncoder()
            encoder.userInfo[Ontology.DateTime.timeZoneOverrideKey] =
                TimeZone.current
            encoder.userInfo[JSONLD.omitsNestedTypesKey] = true
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

            let data = try encoder.encode(result)

            let decoder = JSONDecoder()
            return try decoder.decode(Value.self, from: data)
        }
    }

    public func callAsFunction(_ input: [String: Value]) async throws -> Value {
        try await implementation(input)
    }
}

extension Tool {
    /// The arguments with text decoded where the schema takes an array, object, boolean or number.
    ///
    /// A client keeps the tool list it fetched, sometimes long after an update. It doesn't know an
    /// argument added since, and sends an array or object for it as JSON text (claude.ai does). Reading
    /// that text as the value it spells lets a new argument work before the client lists the tools again.
    /// Text that isn't JSON of the schema's type is left as it is, for the tool to refuse.
    /// Encodes `inputSchema` once per `Tool` instance so repeated `tools/list`, `toolListDigest`,
    /// and argument decoding calls skip JSON encode/decode roundtrips.
    func encodedInputSchema() throws -> Value {
        if let rawInputSchema { return rawInputSchema }
        if let cached = cachedInputSchema.withLock({ $0 }) { return cached }
        let encoded = try Value(encoding: inputSchema)
        cachedInputSchema.withLock { $0 = encoded }
        return encoded
    }

    func decodingJSONText(in arguments: [String: Value]) -> [String: Value] {
        guard arguments.values.contains(where: { $0.stringValue != nil }),
            let schema = try? encodedInputSchema(),
            let properties = schema.objectValue?["properties"]?.objectValue
        else { return arguments }
        var arguments = arguments
        for (name, value) in arguments {
            guard let text = value.stringValue,
                let property = properties[name] ?? properties[Self.currentSpelling(of: name)],
                let type = property.objectValue?["type"]?.stringValue,
                let decoded = Self.decoded(text, as: type)
            else { continue }
            arguments[name] = decoded
        }
        return arguments
    }

    /// The schema's name for an argument given in an older spelling that tools still accept, such as `dry_run`.
    private static func currentSpelling(of name: String) -> String {
        switch name {
        case "identifiers": return "ids"
        case "body": return "includeBody"
        default:
            let words = name.split(separator: "_")
            return words.prefix(1).joined() + words.dropFirst().map(\.capitalized).joined()
        }
    }

    /// `text` read as the schema's `type`, or nil when it isn't one. A client with an old copy of a tool's schema
    /// sends an argument it doesn't know as text, so `"true"` arrives for a boolean and `"[1]"` for an array.
    static func decoded(_ text: String, as type: String) -> Value? {
        switch type {
        case "array", "object":
            guard let decoded = try? JSONDecoder().decode(Value.self, from: Data(text.utf8)),
                type == "array" ? decoded.arrayValue != nil : decoded.objectValue != nil
            else { return nil }
            return decoded
        case "boolean":
            switch text.trimmingCharacters(in: .whitespaces).lowercased() {
            case "true": return .bool(true)
            case "false": return .bool(false)
            default: return nil
            }
        case "integer":
            return Int(text.trimmingCharacters(in: .whitespaces)).map { .int($0) }
        case "number":
            return Double(text.trimmingCharacters(in: .whitespaces)).map { .double($0) }
        default:
            return nil
        }
    }

    /// The tool as `tools/list` returns it to clients.
    func listing() throws -> MCP.Tool { try listing(extraMeta: [:]) }

    /// The tool's `tools/list` entry with `extraMeta` added to its own `_meta`, which wins where both have a key.
    /// Keys in `removing` are left out of both.
    func listing(extraMeta: [String: Value], removing: Set<String> = []) throws -> MCP.Tool {
        let combined = extraMeta.merging(meta ?? [:]) { _, own in own }.filter { !removing.contains($0.key) }
        return MCP.Tool(
            name: name,
            description: description,
            inputSchema: try encodedInputSchema(),
            // Clients show the top-level title in place of the name, as in "Apply Note Edit".
            title: annotations.title,
            annotations: annotations,
            meta: combined.isEmpty ? nil : Metadata(fields: combined)
        )
    }

    /// The tool's `tools/list` entry as pretty-printed JSON with sorted keys,
    /// which Settings copies with "Copy Tool Definition".
    ///
    /// This encodes the same value as the server, with the server's options and line breaks added.
    func definitionJSON() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(listing()), as: UTF8.self)
    }
}

extension CallTool.Result {
    /// Creates the result that reports a tool's error to the client,
    /// or throws a `CancellationError` again if the call was cancelled.
    ///
    /// The MCP SDK sends no response to a request whose handler throws `CancellationError`,
    /// as the MCP specification asks for a request that the client cancelled.
    /// A `CancellationError` from a call that isn't cancelled is reported like any other error,
    /// because a request without a response would wait for the client's timeout.
    init(toolError error: any Error) throws {
        if error is CancellationError, Task.isCancelled {
            throw error
        }
        let text = "Error: \(ToolErrorText.message(for: error))"
        if let refusal = (error as? any ToolRefusalError)?.refusal {
            self.init(refusal: refusal, text: text)
        } else {
            self.init(content: [.text(text)], isError: true)
        }
    }

    /// Runs a tool call from a client connection and returns the result that iMCP's server sends:
    /// audio or image content for audio or image data, JSON text for any other value,
    /// and for an error, the result that ``init(toolError:)`` makes.
    static func forToolCall(
        named name: String,
        connectionID: UUID,
        clientLabel: String = "(not verified)",
        clientName: String = "",
        operation: () async throws -> Value?
    ) async throws -> CallTool.Result? {
        do {
            // The connection can close before the tool starts.
            try Task.checkCancellation()
            guard let value = try await operation() else { return nil }
            log.notice(
                "Tool \(name, privacy: .public) executed successfully for \(connectionID), client \(clientLabel, privacy: .public) \(clientName, privacy: .private(mask: .hash))"
            )
            switch value.binaryValue {
            case (let mimeType, let data)? where mimeType.hasPrefix("audio/"):
                return CallTool.Result(
                    content: [
                        .audio(data, mimeType: mimeType)
                    ],
                    isError: false
                )
            case (let mimeType, let data)? where mimeType.hasPrefix("image/"):
                return CallTool.Result(
                    content: [
                        .image(data, mimeType: mimeType)
                    ],
                    isError: false
                )
            default:
                let encoder = JSONEncoder()
                encoder.userInfo[Ontology.DateTime.timeZoneOverrideKey] = TimeZone.current
                encoder.userInfo[JSONLD.omitsNestedTypesKey] = true
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                let text = String(decoding: try encoder.encode(value), as: UTF8.self)
                return CallTool.Result(content: [.text(text)], isError: false)
            }
        } catch {
            let result: CallTool.Result
            do {
                result = try CallTool.Result(toolError: error)
            } catch {
                log.notice(
                    "Tool \(name, privacy: .public) was cancelled for \(connectionID), client \(clientLabel, privacy: .public) \(clientName, privacy: .private(mask: .hash))"
                )
                throw error
            }
            log.error(
                "Error executing tool \(name, privacy: .public) for \(connectionID), client \(clientLabel, privacy: .public) \(clientName, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)"
            )
            return result
        }
    }
}

/// Information about the tool call in progress.
public enum ToolCallContext {
    /// The client connection that made the call,
    /// so that a tool can tie what it keeps to the connection and remove it when the connection closes.
    @TaskLocal public static var connectionID: UUID?

    /// The name of the client that made the call, for display to the user, when it is known.
    ///
    /// For a connection that iMCP admitted by a verified code signature,
    /// this is the signing identifier, such as `com.anthropic.claude-code`,
    /// which the approval dialog showed.
    /// Otherwise the client reports this name itself, and any process can send any name.
    /// Show it, but do not use it to decide what the call can do.
    @TaskLocal public static var clientName: String?

    /// Whether iMCP verified ``clientName``:
    /// `true` when it's the signing identifier of a client that a verified code signature admitted,
    /// and `false` when the client reported it, or when there's no name.
    /// A window that shows the name can say whether the client chose it.
    @TaskLocal public static var clientNameIsVerified = false

    /// Where a tool that passes on another server's result puts the whole of it.
    @TaskLocal static var reply: ToolReplyBox?

    /// Whether the person already confirmed this change in Siri on their paired iPhone or iPad,
    /// so the Mac must not wait on its own confirmation window.
    ///
    /// Set only for a call from a paired device that allows Siri to make changes, carrying a valid
    /// signed confirmation for exactly that call. The per-service Allow tools that make changes
    /// switches still apply.
    @TaskLocal public static var siriConfirmed: Bool = false

    /// Whether a client's tool call is running, as opposed to iMCP acting on its own (activation, Settings).
    /// A client call must never put up a modal prompt: nobody may be at this Mac, and a modal would block
    /// the call — and on a headless Mac, everything behind it — until someone dismisses it.
    @TaskLocal public static var isClientCall: Bool = false

    /// Whether the call came from a client on another device, which can't name files on this Mac.
    /// A tool that reads a path the caller names keeps such a client to the folders it always allowed.
    @TaskLocal public static var isRemoteClient: Bool = false

    /// Whether the caller may use this tool as one that changes things.
    ///
    /// A tool offered as a reader can find, for one call, that it would act outside what reads may do,
    /// such as a Terminal command with a path outside the shared folders. It then needs what a change needs,
    /// and a caller whose access only reads must get no further.
    /// Only `ToolCallApproval.execute` sets it, so a call that didn't come through it can't make changes.
    @TaskLocal public static var mayMakeChanges: Bool = false

    /// The names of the tools offered to this client for this call, or nil when the server did not
    /// set them (an internal call, a test, or a tool that doesn't need them). A tool that runs other
    /// tools' changes, such as the Notes workspace dispatcher, refuses a change whose inner tool is not
    /// in this set, as an engine relay refuses a change to a tool the client was not offered.
    @TaskLocal public static var offeredToolNames: Set<String>?

    /// Where a tool puts data that only the view of its result reads, such as calendar colors.
    @TaskLocal static var viewData: ToolViewDataBox?
}

/// Data for the view of a tool's result, kept out of the text that the model reads.
final class ToolViewDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String: Value] = [:]

    var data: [String: Value] { lock.withLock { stored } }

    func set(_ key: String, _ value: Value) { lock.withLock { stored[key] = value } }
}

/// A JSON-LD document that lists values in `@graph` under one `@context`.
///
/// Return a list as a graph so that its values keep their Schema.org context
/// without each value repeating it.
public struct JSONLDGraph<Element: Encodable>: Encodable {
    /// The values in the graph.
    public var elements: [Element]

    /// Properties of the document that apply to every value, such as attribution.
    public var properties: [String: Value]

    public init(_ elements: [Element], properties: [String: Value] = [:]) {
        self.elements = elements
        self.properties = properties
    }

    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }

        init(_ stringValue: String) { self.stringValue = stringValue }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        try container.encode("https://schema.org", forKey: Key("@context"))
        try container.encode(elements, forKey: Key("@graph"))
        for (key, value) in properties {
            try container.encode(value, forKey: Key(key))
        }
    }
}

/// A complete MCP tool result, for a tool that passes on another server's.
struct ToolReply: Sendable, Equatable {
    /// The MCP content blocks.
    var content: [Value]
    var structuredContent: Value?
    var meta: [String: Value]?
    var isError: Bool
}

/// Carries a tool's complete result past the value that the tool returns.
final class ToolReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ToolReply?

    var reply: ToolReply? { lock.withLock { stored } }

    func set(_ reply: ToolReply) { lock.withLock { stored = reply } }
}

/// The value a phone or Siri caller reads for a Mac tool result.
///
/// Text blocks decode as JSON when they are JSON, as before. A result with no text block falls
/// back to its structured content instead of an empty list. Image, audio, and resource blocks are
/// reported by kind, type, and size instead of being dropped silently, their data never included.
/// Base64 payloads under a `data`, `content`, or `blob` field are cut short with a note saying
/// how long the original was, so the result stays usable in a short Siri turn.
enum ToolResultText {
    /// How long a base64 field may be before it is cut short.
    static let base64FieldLimit = 512
    /// How much of a cut-short field is kept.
    static let base64FieldKept = 256

    static func value(from result: MCP.CallTool.Result) -> Value {
        var texts: [String] = []
        var notes: [String] = []
        for item in result.content {
            switch item {
            case .text(let text, _, _):
                texts.append(text)
            case .image(let data, let mimeType, _, _):
                notes.append("[image content: \(mimeType), \(data.count) bytes]")
            case .audio(let data, let mimeType, _, _):
                notes.append("[audio content: \(mimeType), \(data.count) bytes]")
            case .resource(let resource, _, _):
                switch resource.body {
                case .text(let text):
                    texts.append(text)
                case .blob(let blob):
                    notes.append(
                        "[resource \(resource.uri) (\(resource.mimeType ?? "unknown type"), \(blob.count) bytes)]"
                    )
                }
            case .resourceLink(let link):
                notes.append("[resource link: \(link.name) \(link.uri) (\(link.mimeType ?? "unknown type"))]")
            case .unknown:
                notes.append("[content of a kind this version doesn't know]")
            }
        }
        if texts.isEmpty {
            if let structured = result.structuredContent {
                let value = truncatingBase64(structured)
                return notes.isEmpty ? value : .array([value] + notes.map(Value.string))
            }
            if notes.count == 1 { return .string(notes[0]) }
            return notes.isEmpty ? .array([]) : .array(notes.map(Value.string))
        }
        var values = texts.map { text in
            truncatingBase64((try? JSONDecoder().decode(Value.self, from: Data(text.utf8))) ?? .string(text))
        }
        values.append(contentsOf: notes.map(Value.string))
        return values.count == 1 ? values[0] : .array(values)
    }

    /// The value with every long base64 field cut short, recursively.
    static func truncatingBase64(_ value: Value) -> Value {
        switch value {
        case .object(let object):
            var out: [String: Value] = [:]
            for (key, value) in object {
                out[key] = truncatingField(key, truncatingBase64(value))
            }
            return .object(out)
        case .array(let array):
            return .array(array.map(truncatingBase64))
        default:
            return value
        }
    }

    private static func truncatingField(_ key: String, _ value: Value) -> Value {
        guard ["data", "content", "blob", "base64", "database64"].contains(key.lowercased()),
            let text = value.stringValue, text.count > base64FieldLimit, isBase64(text)
        else { return value }
        return .string("\(text.prefix(base64FieldKept))…[truncated, was \(text.count) base64 characters]")
    }

    /// Whether the text is nothing but base64 characters, so prose under a `content` key stays whole.
    private static func isBase64(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 65 ... 90, 97 ... 122, 48 ... 57, 43, 47, 45, 95, 61: return true
            default: return false
            }
        }
    }
}

/// An error whose description, failure reason, and recovery suggestion a client may read.
///
/// Conform only an error type of iMCP's own, after checking that its text is meant for clients.
/// For any other error, the client gets only the domain and code.
protocol ClientReadableError: LocalizedError {}

/// An error that a tool throws when a setting in iMCP refuses the call.
protocol ToolRefusalError: ClientReadableError {
    /// Why the call was refused, or `nil` if the error is about something else.
    var refusal: ToolRefusal? { get }
}

/// The text a client reads for a tool's error.
enum ToolErrorText {
    /// Returns the text that tells the client what went wrong.
    ///
    /// A ``ClientReadableError``, or an `NSError` in one of iMCP's own domains,
    /// is described by its message, then its reason and suggestion, when it has them.
    /// So is one from an Apple framework whose messages are fixed sentences.
    /// Any other error is described by its domain and code only,
    /// because its text can hold file paths or other private data.
    /// The domain and code of an error, and those of the error that caused it, identify it in a bug report.
    static func message(for error: any Error) -> String {
        if let error = error as? any ClientReadableError, let message = error.errorDescription, !message.isEmpty {
            return message.adding(error.failureReason).adding(error.recoverySuggestion)
        }
        if let message = musicMessage(for: error) { return message }
        let systemError = error as NSError
        let (domain, code) = (systemError.domain, systemError.code)
        var message = "The operation failed"
        if domain == "MKErrorDomain", let text = mapKitMessages[code] {
            message = text
        } else if clientReadableDomains.contains(domain) || frameworkDomains.contains(domain) {
            message = systemError.localizedDescription
                .adding(systemError.localizedFailureReason)
                .adding(systemError.localizedRecoverySuggestion)
        }
        // Foundation's description of an error without one ends with the second form.
        if !message.contains("(\(domain) \(code))"), !message.contains("(\(domain) error \(code).)") {
            message += " (\(domain) \(code))"
        }
        if let cause = systemError.userInfo[NSUnderlyingErrorKey] as? NSError {
            message += " (caused by \(cause.domain) \(cause.code))"
        }
        return message
    }

    /// What to say for each `MKError.Code`.
    ///
    /// iMCP writes these texts, because MapKit's own can name a place from the request.
    /// The helper shares this file and doesn't use MapKit, so the codes are numbers.
    private static let mapKitMessages: [Int: String] = [
        1: "Apple Maps couldn't complete the request.",
        2: "Apple Maps couldn't be reached or failed. Check the internet connection and try again.",
        3: "Apple Maps got too many requests. Wait a minute and try again.",
        4: "Apple Maps found no such place.",
        5: "Apple Maps found no route between these places.",
        6: "Apple Maps sent an answer that couldn't be read.",
    ]

    /// The domains of the `NSError`s that iMCP's services create, whose messages iMCP writes.
    ///
    /// The client gets only the domain and code of an error in a domain that isn't listed.
    private static let clientReadableDomains: Set<String> = [
        "CalendarError",
        "CaptureServiceError",
        "ContactsError",
        "ContactsService",
        "LocationServiceError",
        "MapsServiceError",
        "MusicServiceError",
        "NotesDownloadsWriter",
        "NotesTemplateExporter",
        "RemindersError",
        "ShortcutsError",
        "SoundError",
        "VoicemailStoreError",
        "WeatherServiceError",
    ]

    /// The domains of Apple's frameworks whose messages are fixed sentences, such as "Directions Not Available"
    /// or "Attendees cannot be changed.", so they hold nothing private and say what to do next.
    ///
    /// Leave out any domain whose messages can name a file, such as `NSCocoaErrorDomain`.
    private static let frameworkDomains: Set<String> = [
        "AVFoundationErrorDomain",
        "EKErrorDomain",
        "MKErrorDomain",
        "MusicKit.MusicSubscription.Error",
        "MusicKit.MusicTokenRequestError",
        "WeatherKit.WeatherError",
        "com.apple.ScreenCaptureKit.SCStreamErrorDomain",
        "com.apple.healthkit",
    ]

    /// Apple Music's own answer to a request it refused, which holds nothing from this Mac.
    /// MusicKit prints the whole response over many lines; its title and detailText are the message.
    private static func musicMessage(for error: any Error) -> String? {
        let described = String(describing: error)
        guard described.hasPrefix("MusicDataRequest.Error(") else { return nil }
        let parts = ["title", "detailText"].compactMap { field -> String? in
            guard
                let line = described.split(separator: "\n").first(where: {
                    $0.trimmingCharacters(in: .whitespaces).hasPrefix("\(field): ")
                })
            else { return nil }
            return line.trimmingCharacters(in: .whitespaces).dropFirst(field.count + 2)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\","))
        }
        return parts.isEmpty ? nil : "Apple Music refused the request: " + parts.joined(separator: ". ")
    }
}

extension String {
    /// Returns this message with another sentence after it, unless there is none or the message already has it.
    fileprivate func adding(_ sentence: String?) -> String {
        guard let sentence, !sentence.isEmpty, !contains(sentence) else { return self }
        let end = last.map { ".!?:".contains($0) } == true ? "" : "."
        return "\(self)\(end) \(sentence)"
    }
}
