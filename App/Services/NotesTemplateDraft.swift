import Foundation

// The Export Templates window's model: the element catalog, one open template's edits, and its JSON.
// The element names, groups, samples, and edit rules are ported from NotesCTL's visual template editor
// (`template_editor_assets/app.js`, MIT, Federico Viticci; see App/THIRD-PARTY-NOTICES.md).

/// One element of a note that a Markdown export template has a rule for.
struct NotesTemplateElement: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let symbol: String
    let summary: String
    /// Text of this kind, as the editor shows it before and after the rule.
    let sample: String

    struct Group: Identifiable, Equatable, Sendable {
        let name: String
        let elements: [NotesTemplateElement]
        var id: String { name }
    }

    static let groups: [Group] = [
        Group(
            name: "Whole Note",
            elements: [
                .init(
                    "document.header",
                    "Note header",
                    "arrow.up.to.line",
                    "Added before every exported note",
                    "Template Preview"
                ),
                .init(
                    "document.footer",
                    "Note footer",
                    "arrow.down.to.line",
                    "Added after every exported note",
                    "Template Preview"
                ),
                .init(
                    "document.separator",
                    "Between notes",
                    "minus",
                    "Sits between notes when you export more than one",
                    "Next note"
                ),
            ]
        ),
        Group(
            name: "Paragraphs",
            elements: [
                .init("block.title", "Title", "textformat.size.larger", "The note's title", "Template Preview"),
                .init("block.heading", "Heading", "textformat.size", "A heading paragraph", "A heading"),
                .init(
                    "block.subheading",
                    "Subheading",
                    "textformat.size.smaller",
                    "A subheading paragraph",
                    "A subheading"
                ),
                .init("block.body", "Body text", "text.alignleft", "An ordinary paragraph", "A body paragraph"),
                .init("block.bulleted", "Bullet", "list.bullet", "An item in a bulleted list", "A bullet"),
                .init("block.dashed", "Dash", "list.dash", "An item in a dashed list", "A dashed item"),
                .init(
                    "block.numbered",
                    "Numbered item",
                    "list.number",
                    "An item in a numbered list",
                    "A numbered item"
                ),
                .init(
                    "block.checklist.checked",
                    "Checked item",
                    "checkmark.circle.fill",
                    "A finished checklist item",
                    "Finished task"
                ),
                .init("block.checklist.unchecked", "Unchecked item", "circle", "An open checklist item", "Open task"),
                .init(
                    "block.code",
                    "Monospaced",
                    "chevron.left.forwardslash.chevron.right",
                    "A monospaced paragraph",
                    "let ready = true"
                ),
                .init("paragraph.quote", "Block quote", "text.quote", "A quoted paragraph", "A quoted paragraph"),
            ]
        ),
        Group(
            name: "Text Formatting",
            elements: [
                .init("inline.bold", "Bold", "bold", "Bold text", "Bold words"),
                .init("inline.italic", "Italic", "italic", "Italic text", "Italic words"),
                .init("inline.underline", "Underline", "underline", "Underlined text", "Underlined words"),
                .init("inline.strikethrough", "Strikethrough", "strikethrough", "Struck-through text", "Struck words"),
                .init("inline.link", "Link", "link", "Linked text", "Example site"),
                .init("inline.superscript", "Superscript", "textformat.superscript", "Superscript text", "2"),
                .init("inline.subscript", "Subscript", "textformat.subscript", "Subscript text", "2"),
                .init(
                    "inline.highlight.purple",
                    "Purple highlight",
                    "highlighter",
                    "Text highlighted in purple",
                    "Purple note"
                ),
                .init(
                    "inline.highlight.pink",
                    "Pink highlight",
                    "highlighter",
                    "Text highlighted in pink",
                    "Pink note"
                ),
                .init(
                    "inline.highlight.orange",
                    "Orange highlight",
                    "highlighter",
                    "Text highlighted in orange",
                    "Orange note"
                ),
                .init(
                    "inline.highlight.mint",
                    "Mint highlight",
                    "highlighter",
                    "Text highlighted in mint",
                    "Mint note"
                ),
                .init(
                    "inline.highlight.blue",
                    "Blue highlight",
                    "highlighter",
                    "Text highlighted in blue",
                    "Important context"
                ),
                .init("inline.color", "Colored text", "paintpalette", "Text with its own color", "Colored words"),
            ]
        ),
        Group(
            name: "Attachments",
            elements: [
                .init("attachment.image", "Image", "photo", "An image", "sample image.png"),
                .init(
                    "attachment.drawing.classic",
                    "Classic drawing",
                    "pencil.tip",
                    "A drawing from an older version of Notes",
                    "classic drawing.svg"
                ),
                .init("attachment.drawing.paper", "Drawing", "pencil.and.scribble", "A drawing", "paper drawing.svg"),
                .init("attachment.table", "Table", "tablecells", "A table", "| Feature | Status |"),
                .init("attachment.audio", "Audio", "waveform", "An audio file or recording", "recording.m4a"),
                .init("attachment.video", "Video", "video", "A video", "clip.mov"),
                .init("attachment.pdf", "PDF", "doc.richtext", "A PDF", "document.pdf"),
                .init("attachment.scan", "Scan", "doc.viewfinder", "A scanned document", "scan.png"),
                .init("attachment.map", "Map", "map", "A map", "Rome"),
                .init(
                    "attachment.url.image",
                    "Image link",
                    "photo.on.rectangle",
                    "A link card whose address is an image",
                    "cdn.example.com/preview.png"
                ),
                .init("attachment.url", "Link card", "safari", "A link card", "Example link"),
                .init("attachment.other", "Other file", "paperclip", "Any other attached file", "archive.zip"),
            ]
        ),
    ]

    static let all: [NotesTemplateElement] = groups.flatMap(\.elements)
    private static let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })

    static func element(_ id: String) -> NotesTemplateElement? { byID[id] }

    private init(_ id: String, _ name: String, _ symbol: String, _ summary: String, _ sample: String) {
        self.id = id
        self.name = name
        self.symbol = symbol
        self.summary = summary
        self.sample = sample
    }
}

/// One open template: every rule filled in, as the renderer needs them.
struct NotesTemplateDraft: Equatable, Sendable {
    enum Mode: String, CaseIterable, Identifiable, Sendable {
        case wrap, linePrefix, pattern, plain, omit

        var id: String { rawValue }

        var title: String {
            switch self {
            case .wrap: "Wrap"
            case .linePrefix: "Prefix Lines"
            case .pattern: "Pattern"
            case .plain: "Keep As Is"
            case .omit: "Remove"
            }
        }

        var help: String {
            switch self {
            case .wrap: "Puts text before and after the content."
            case .linePrefix: "Adds text to the start of every line."
            case .pattern: "Replaces the element with your own text. Put {{content}} where the text from Notes goes."
            case .plain: "Exports the text with nothing added."
            case .omit: "Leaves this element out of the export."
            }
        }
    }

    struct Rule: Equatable, Sendable {
        var mode: Mode
        var before = ""
        var after = ""
        var value = ""
        var join: String?
        var format: String?

        init(mode: Mode) { self.mode = mode }

        fileprivate init(_ raw: [String: Any]) {
            mode = (raw["mode"] as? String).flatMap(Mode.init) ?? .plain
            before = raw["before"] as? String ?? ""
            after = raw["after"] as? String ?? ""
            value = raw["value"] as? String ?? ""
            join = raw["join"] as? String
            format = raw["format"] as? String
        }

        /// Only the keys that the mode takes, which is all the validator accepts.
        fileprivate var json: [String: Any] {
            var raw: [String: Any] = ["mode": mode.rawValue]
            switch mode {
            case .wrap:
                raw["before"] = before
                raw["after"] = after
            case .linePrefix, .pattern:
                raw["value"] = value
            case .plain, .omit:
                break
            }
            if let join { raw["join"] = join }
            if let format { raw["format"] = format }
            return raw
        }

        static func == (left: Rule, right: Rule) -> Bool {
            NSDictionary(dictionary: left.json).isEqual(to: right.json)
        }

        /// The rule in one line, for the element list and the Changes tab.
        var summary: String {
            func shown(_ text: String) -> String { text.replacingOccurrences(of: "\n", with: "⏎") }
            switch mode {
            case .omit: return "Removed"
            case .plain: return "Nothing added"
            case .wrap: return shown(before) + "Text" + shown(after)
            case .linePrefix: return shown(value) + "Text"
            case .pattern: return value.isEmpty ? "Empty" : shown(value)
            }
        }
    }

    var name: String
    var description: String
    var rules: [String: Rule]
    var inlineOrder: [String]
    /// Kept as the template had them. The window edits the two link options only.
    var titleFallback: Bool
    var richLinkImages: Bool
    var captionFromItalicParagraph: Bool
    var assetMode: String
    var assetPathStyle: String
    var assetDirectory: String

    /// The built-in template, which the edits are compared with.
    static let standard = NotesTemplateDraft(normalized: NotesTemplates.standardTemplate())

    /// Reads a template as stored or imported. Throws the validator's message when it isn't one.
    init(template: Any) throws {
        self.init(normalized: try NotesTemplates.validated(template))
    }

    private init(normalized: [String: Any]) {
        name = normalized["name"] as? String ?? ""
        description = normalized["description"] as? String ?? ""
        rules = (normalized["rules"] as? [String: Any] ?? [:]).compactMapValues {
            ($0 as? [String: Any]).map(Rule.init)
        }
        inlineOrder = normalized["inlineOrder"] as? [String] ?? NotesTemplates.inlineOrderValues
        let options = normalized["options"] as? [String: Any] ?? [:]
        titleFallback = options["titleFallback"] as? Bool ?? true
        richLinkImages = options["richLinkImages"] as? Bool ?? false
        captionFromItalicParagraph = options["richLinkImageCaption"] as? String == "followingItalicParagraph"
        let assets = normalized["assets"] as? [String: Any] ?? [:]
        assetMode = assets["mode"] as? String ?? "copy"
        assetPathStyle = assets["pathStyle"] as? String ?? "relative"
        assetDirectory = assets["directory"] as? String ?? "{{exportStem}}.assets"
    }

    /// A copy of the standard template to start a new one from.
    static func untitled() -> NotesTemplateDraft {
        var draft = standard
        draft.name = "Untitled Template"
        draft.description = ""
        return draft
    }

    // MARK: Rules

    func rule(_ id: String) -> Rule { rules[id] ?? Rule(mode: .plain) }

    private var linkOptionsChanged: Bool {
        richLinkImages != Self.standard.richLinkImages
            || captionFromItalicParagraph != Self.standard.captionFromItalicParagraph
    }

    func isChanged(_ id: String) -> Bool {
        rule(id) != Self.standard.rule(id) || (id == "attachment.url.image" && linkOptionsChanged)
    }

    var changedIDs: [String] { NotesTemplates.ruleIDs.filter(isChanged) }
    var isOrderChanged: Bool { inlineOrder != Self.standard.inlineOrder }

    /// Changes how an element is written, keeping its spacing and drawing format.
    mutating func setMode(_ mode: Mode, of id: String) {
        guard rule(id).mode != mode else { return }
        rules[id, default: Rule(mode: .plain)].mode = mode
    }

    mutating func reset(_ id: String) {
        rules[id] = Self.standard.rule(id)
        if id == "attachment.url.image" {
            richLinkImages = Self.standard.richLinkImages
            captionFromItalicParagraph = Self.standard.captionFromItalicParagraph
        }
    }

    mutating func resetOrder() { inlineOrder = Self.standard.inlineOrder }

    mutating func setRichLinkImages(_ isOn: Bool) {
        richLinkImages = isOn
        if !isOn { captionFromItalicParagraph = false }
    }

    mutating func setCaptionFromItalicParagraph(_ isOn: Bool) {
        captionFromItalicParagraph = isOn
        if isOn { richLinkImages = true }
    }

    mutating func moveInlineFormat(_ name: String, by offset: Int) {
        guard let index = inlineOrder.firstIndex(of: name), inlineOrder.indices.contains(index + offset) else { return }
        inlineOrder.swapAt(index, index + offset)
    }

    // MARK: JSON

    /// The template to save. `full` spells out every rule; without it, only what differs from the standard template.
    func template(full: Bool = false) -> [String: Any] {
        let ids = full ? NotesTemplates.ruleIDs : NotesTemplates.ruleIDs.filter { rule($0) != Self.standard.rule($0) }
        var raw: [String: Any] = [
            "schemaVersion": NotesTemplates.schemaVersion,
            "name": name,
            "description": description,
            "extends": NotesTemplates.standardName,
            "rules": Dictionary(uniqueKeysWithValues: ids.map { ($0, rule($0).json) }),
        ]
        if full || isOrderChanged { raw["inlineOrder"] = inlineOrder }
        if full || linkOptionsChanged || titleFallback != Self.standard.titleFallback {
            raw["options"] =
                [
                    "titleFallback": titleFallback,
                    "richLinkImages": richLinkImages,
                    "richLinkImageCaption": captionFromItalicParagraph ? "followingItalicParagraph" : "none",
                ] as [String: Any]
        }
        let standard = Self.standard
        if full || assetMode != standard.assetMode || assetPathStyle != standard.assetPathStyle
            || assetDirectory != standard.assetDirectory
        {
            raw["assets"] = ["mode": assetMode, "pathStyle": assetPathStyle, "directory": assetDirectory]
        }
        return raw
    }

    func json(full: Bool = false) -> String {
        Self.json(of: template(full: full))
    }

    func ruleJSON(_ id: String) -> String {
        Self.json(of: [id: rule(id).json])
    }

    private static func json(of object: [String: Any]) -> String {
        let data = try? JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        return data.map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// Reads a template from JSON text, checked as a saved one is.
    init(json: String) throws {
        let data = Data(json.utf8)
        guard data.count <= NotesTemplates.maximumBytes else {
            throw NotesWriteError.invalid("template exceeds the \(NotesTemplates.maximumBytes)-byte limit")
        }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw NotesWriteError.invalid("This isn't JSON: \(error.localizedDescription)")
        }
        try self.init(template: object)
    }

    // MARK: Preview

    /// The element's sample text as its rule writes it.
    func preview(of id: String) -> String {
        let content = NotesTemplateElement.element(id)?.sample ?? "Sample"
        let rule = rule(id)
        let context = Self.sampleValues(id: id, content: content)
        func filled(_ text: String) -> String {
            context.reduce(text) { text, value in
                text.replacingOccurrences(
                    of: "\\{\\{\\s*\(value.key)\\s*\\}\\}",
                    with: NSRegularExpression.escapedTemplate(for: value.value),
                    options: .regularExpression
                )
            }
        }
        switch rule.mode {
        case .omit: return ""
        case .plain: return content
        case .wrap: return filled(rule.before) + content + filled(rule.after)
        case .linePrefix:
            return content.split(separator: "\n", omittingEmptySubsequences: false)
                .map { filled(rule.value) + $0 }.joined(separator: "\n")
        case .pattern: return filled(rule.value)
        }
    }

    private static func sampleValues(id: String, content: String) -> [(key: String, value: String)] {
        let isImageLink = id == "attachment.url.image"
        let last = id.split(separator: ".").last.map(String.init) ?? ""
        return [
            ("title", "Template Preview"), ("id", "42"), ("uuid", "SAMPLE-NOTE-UUID"), ("folder", "Samples"),
            ("account", "iCloud"), ("created", "2026-07-10T10:00:00+02:00"), ("modified", "2026-07-10T10:05:00+02:00"),
            ("tags", "preview, notes"), ("index", "1"), ("checked", last == "checked" ? "true" : "false"),
            ("url", isImageLink ? "https://cdn.example.com/preview.png" : "https://example.com"),
            ("path", "preview.assets/sample.png"), ("alt", isImageLink ? "A caption" : content),
            ("caption", isImageLink ? "A caption" : ""), ("filename", content),
            ("kind", id.split(separator: ".").dropFirst().first.map(String.init) ?? ""),
            ("uti", id == "attachment.drawing.paper" ? "com.apple.paper" : "public.data"), ("color", "#3366FF"),
            ("highlight", last), ("exportStem", "preview"),
            // Last, so that text from the note is never read as a variable.
            ("content", content),
        ]
    }

    // MARK: Saved names

    /// A file-safe name for a template titled `title`, never the built-in one's.
    static func slug(for title: String) -> String {
        let folded = title.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
        var slug = ""
        for scalar in folded.unicodeScalars {
            let isKept =
                scalar.isASCII && (scalar.properties.isAlphabetic || ("0" ... "9").contains(scalar) || scalar == "_")
            if isKept { slug.unicodeScalars.append(scalar) } else if !slug.hasSuffix("-") { slug += "-" }
        }
        slug = String(slug.trimmingCharacters(in: CharacterSet(charactersIn: "-_")).prefix(64))
        guard NotesTemplates.validName(slug) != nil else { return "notes-template" }
        return slug == NotesTemplates.standardName ? "custom-markdown" : slug
    }

    /// Asks an AI app to save this exact template under `name`.
    func prompt(savingAs name: String) -> String {
        """
        Save this Apple Notes export template with iMCP+. Call notes_validate_template first, then notes_save_template \
        with the name “\(name)”. Don't change the JSON.

        ```json
        \(json())
        ```
        """
    }
}
