import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The state of the Export Templates window: the open template, what is selected, and where it was saved.
///
/// It reads and writes the saved templates only. It never opens a note: the preview is a built-in sample.
@MainActor
@Observable
final class NotesTemplateEditorModel {
    enum Filter: String, CaseIterable, Identifiable {
        case all = "All"
        case changed = "Changed"
        case standard = "Standard"
        var id: String { rawValue }
    }

    enum Output: String, CaseIterable, Identifiable {
        case markdown = "Markdown"
        case json = "JSON"
        case changes = "Changes"
        var id: String { rawValue }
    }

    var draft: NotesTemplateDraft {
        didSet {
            guard draft != oldValue else { return }
            render()
            refreshJSON()
        }
    }
    var selection: String? = "block.title"
    var search = ""
    var filter = Filter.all
    var output = Output.markdown
    var showsFullJSON = false {
        didSet { refreshJSON() }
    }
    /// The JSON tab's text, which can hold edits that aren't applied yet.
    var jsonText = ""
    var isEditingJSON = false
    private(set) var markdown = ""
    /// Why the open template can't be rendered or saved, or nil.
    private(set) var problem: String?
    private(set) var savedNames: [String] = []
    /// The name of the saved template that is open, or nil for one that was never saved.
    private(set) var openName: String?
    /// A short message under the preview, such as "Copied".
    var notice: String?
    var errorMessage: String?

    @ObservationIgnored let insertion = TemplateTextInsertion()
    @ObservationIgnored private let store: NotesTemplateStore
    private var savedDraft: NotesTemplateDraft

    init(store: NotesTemplateStore = NotesTemplateStore()) {
        self.store = store
        let draft = NotesTemplateDraft.untitled()
        self.draft = draft
        savedDraft = draft
        render()
        refreshJSON()
        reloadNames()
    }

    var isDirty: Bool { draft != savedDraft }
    var selectedID: String { selection ?? "block.title" }

    var visibleGroups: [NotesTemplateElement.Group] {
        let needle = search.trimmingCharacters(in: .whitespaces)
        return NotesTemplateElement.groups.compactMap { group in
            let elements = group.elements.filter { element in
                switch filter {
                case .all: break
                case .changed: guard draft.isChanged(element.id) else { return false }
                case .standard: guard !draft.isChanged(element.id) else { return false }
                }
                return needle.isEmpty || Self.matches(element, needle, in: draft)
            }
            return elements.isEmpty ? nil : .init(name: group.name, elements: elements)
        }
    }

    /// Finds an element by its name, its rule's ID, or what the rule writes.
    static func matches(_ element: NotesTemplateElement, _ needle: String, in draft: NotesTemplateDraft) -> Bool {
        [element.name, element.summary, element.id, draft.rule(element.id).summary]
            .contains { $0.localizedCaseInsensitiveContains(needle) }
    }

    private func render() {
        do {
            markdown = try NotesTemplateExporter.sample(template: draft.template(full: true)).markdown
            problem = nil
        } catch {
            problem = Self.message(error)
        }
    }

    func refreshJSON() {
        jsonText = draft.json(full: showsFullJSON)
        isEditingJSON = false
    }

    func reloadNames() {
        savedNames = store.list().map(\.name)
    }

    // MARK: Opening

    func startNew() {
        replaceDraft(.untitled(), name: nil)
    }

    func open(_ name: String) {
        do {
            replaceDraft(try NotesTemplateDraft(template: store.load(name)), name: name)
        } catch {
            errorMessage = Self.message(error)
        }
    }

    func importFile(_ url: URL) {
        let isScoped = url.startAccessingSecurityScopedResource()
        defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= NotesTemplates.maximumBytes else {
                throw NotesWriteError.invalid("the file is larger than a template can be")
            }
            draft = try NotesTemplateDraft(json: String(contentsOf: url, encoding: .utf8))
            refreshJSON()
            show("Imported “\(url.lastPathComponent)”. It isn't saved yet.")
        } catch {
            errorMessage = Self.message(error)
        }
    }

    func applyJSON() {
        do {
            draft = try NotesTemplateDraft(json: jsonText)
            refreshJSON()
            show("JSON applied")
        } catch {
            errorMessage = Self.message(error)
        }
    }

    private func replaceDraft(_ new: NotesTemplateDraft, name: String?) {
        savedDraft = new
        draft = new
        openName = name
        notice = nil
        refreshJSON()
    }

    // MARK: Saving

    var suggestedName: String { openName ?? NotesTemplateDraft.slug(for: draft.name) }

    func isTaken(_ name: String) -> Bool { savedNames.contains(name) }

    /// Saves under `name`. Returns false, with the reason in `errorMessage`, when it can't.
    func save(as name: String, replacing: Bool) -> Bool {
        do {
            _ = try store.save(name: name, template: draft.template(), force: replacing)
            openName = name
            savedDraft = draft
            errorMessage = nil
            reloadNames()
            show("Saved as “\(name)”")
            return true
        } catch {
            errorMessage = Self.message(error)
            reloadNames()
            return false
        }
    }

    /// Deletes the saved template that is open. What it held stays in the window, unsaved.
    func deleteOpen() {
        guard let name = openName else { return }
        do {
            _ = try store.delete(name)
            openName = nil
            savedDraft = .untitled()
            show("Deleted “\(name)”")
        } catch {
            errorMessage = Self.message(error)
        }
        reloadNames()
    }

    func copy(_ text: String, notice: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        show(notice)
    }

    func show(_ text: String) {
        notice = text
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if self?.notice == text { self?.notice = nil }
        }
    }

    private static func message(_ error: Error) -> String {
        let text = (error as? NotesWriteError)?.errorDescription ?? error.localizedDescription
        return text.replacingOccurrences(of: "Invalid argument: ", with: "")
            .replacingOccurrences(of: "invalid template: ", with: "")
    }
}

// MARK: - Window

/// Owns the Export Templates window, a plain window built as the Settings window is.
@MainActor
final class NotesTemplateWindowController: NSObject, NSWindowDelegate {
    static let shared = NotesTemplateWindowController()
    static let defaultSize = NSSize(width: 1180, height: 740)

    private var window: NSWindow?
    private var model: NotesTemplateEditorModel?

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        if let window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            return
        }
        let model = NotesTemplateEditorModel()
        let window = Self.makeWindow(model: model)
        window.setFrameAutosaveName("iMCPExportTemplatesWindow")
        window.delegate = self
        self.model = model
        self.window = window
        window.makeKeyAndOrderFront(nil)
        SettingsWindowController.clearInitialFocus(in: window)
    }

    /// Builds the window. Debug screenshots build it too.
    static func makeWindow(model: NotesTemplateEditorModel) -> NSWindow {
        let hosting = NSHostingController(rootView: NotesTemplateEditor(model: model))
        hosting.sizingOptions = []
        hosting.view.frame = NSRect(origin: .zero, size: defaultSize)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.identifier = NSUserInterfaceItemIdentifier("exportTemplates")
        window.title = "Export Templates"
        window.contentViewController = hosting
        window.setContentSize(defaultSize)
        window.contentMinSize = NSSize(width: 860, height: 520)
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .unified
        window.center()
        return window
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard model?.isDirty == true else { return true }
        let alert = NSAlert()
        alert.messageText = "Close without saving this template?"
        alert.informativeText = "Your changes will be lost."
        alert.addButton(withTitle: "Keep Editing")
        alert.addButton(withTitle: "Don't Save").hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        model = nil
    }
}

// MARK: - Editor

struct NotesTemplateEditor: View {
    @Bindable var model: NotesTemplateEditorModel
    @State private var isSaving = false
    @State private var isFinding = false
    @State private var isImporting = false
    @State private var isDeleting = false
    /// The template to open once the person agrees to lose the open one's changes.
    @State private var pendingOpen: PendingOpen?
    @FocusState private var isSearchFocused: Bool

    private enum PendingOpen: Equatable {
        case new
        case saved(String)
        case importing
    }

    var body: some View {
        NavigationSplitView {
            elementList
                .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 320)
        } detail: {
            HSplitView {
                TemplateRuleEditor(model: model)
                    .frame(minWidth: 320, idealWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
                TemplatePreview(model: model)
                    .frame(minWidth: 300, idealWidth: 480, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(model.draft.name.isEmpty ? "Untitled Template" : model.draft.name)
        .navigationSubtitle(model.isDirty ? "Not saved" : (model.openName ?? "New template"))
        .toolbar { toolbar }
        .background { shortcuts }
        .sheet(isPresented: $isSaving) { TemplateSaveSheet(model: model) }
        .sheet(isPresented: $isFinding) { TemplateElementFinder(model: model) }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.json]) { result in
            if case .success(let url) = result { model.importFile(url) }
        }
        .alert(
            "Open another template without saving this one?",
            isPresented: Binding(get: { pendingOpen != nil }, set: { if !$0 { pendingOpen = nil } }),
            presenting: pendingOpen
        ) { pending in
            Button("Don't Save", role: .destructive) { perform(pending) }
            Button("Keep Editing", role: .cancel) {}
        } message: { _ in
            Text("Your changes will be lost.")
        }
        .alert("Delete “\(model.openName ?? "")”?", isPresented: $isDeleting) {
            Button("Delete", role: .destructive) { model.deleteOpen() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("AI apps can no longer export with this template. It stays open here until you close it.")
        }
        .alert(
            "That didn't work",
            // The save sheet shows its own errors.
            isPresented: Binding(
                get: { model.errorMessage != nil && !isSaving },
                set: { if !$0 { model.errorMessage = nil } }
            )
        ) {
            Button("OK") { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    private var elementList: some View {
        List(selection: $model.selection) {
            ForEach(model.visibleGroups) { group in
                Section(group.name) {
                    ForEach(group.elements) { element in
                        elementRow(element).tag(element.id)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .overlay {
            if model.visibleGroups.isEmpty {
                ContentUnavailableView(
                    model.search.isEmpty ? "Nothing Here" : "No Matches",
                    systemImage: "magnifyingglass",
                    description: Text(
                        model.search.isEmpty && model.filter == .changed
                            ? "Elements you change show up here." : "Try another name."
                    )
                )
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 8) {
                TextField("Search Elements", text: $model.search)
                    .textFieldStyle(.roundedBorder)
                    .focused($isSearchFocused)
                Picker("Show", selection: $model.filter) {
                    ForEach(NotesTemplateEditorModel.Filter.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    private func elementRow(_ element: NotesTemplateElement) -> some View {
        let isChanged = model.draft.isChanged(element.id)
        return Label {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(element.name)
                    Text(model.draft.rule(element.id).summary)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if isChanged {
                    Circle().fill(.yellow).frame(width: 7, height: 7)
                }
            }
        } icon: {
            Image(systemName: element.symbol)
        }
        .help(element.id)
        .accessibilityElement(children: .combine)
        .accessibilityValue(isChanged ? "Changed" : "Standard")
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem {
            Menu("Open", systemImage: "folder") {
                Button("New Template") { request(.new) }
                Button("Import…") { request(.importing) }
                if !model.savedNames.isEmpty {
                    Section("Saved Templates") {
                        ForEach(model.savedNames, id: \.self) { name in
                            Button(name) { request(.saved(name)) }
                        }
                    }
                }
                if let name = model.openName {
                    Divider()
                    Button("Delete “\(name)”…", role: .destructive) { isDeleting = true }
                }
            }
            .help("Start a new template or open another one")
        }
        ToolbarItem {
            Button("Find Element", systemImage: "magnifyingglass") { isFinding = true }
                .help("Find an element (⌘K)")
        }
        ToolbarItem {
            Button("Save…") { startSaving() }
                .disabled(model.problem != nil)
                .help("Save this template (⌘S)")
        }
    }

    /// The window's keyboard shortcuts. iMCP+ has no menus of its own to carry them.
    private var shortcuts: some View {
        Group {
            Button("Find Element") { isFinding = true }.keyboardShortcut("k")
            Button("Search Elements") { isSearchFocused = true }.keyboardShortcut("f")
            Button("Save") { if model.problem == nil { startSaving() } }.keyboardShortcut("s")
            ForEach(Array(NotesTemplateEditorModel.Output.allCases.enumerated()), id: \.element) { index, output in
                Button(output.rawValue) { model.output = output }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
            }
        }
        .opacity(0)
        .accessibilityHidden(true)
    }

    private func startSaving() {
        model.errorMessage = nil
        model.reloadNames()
        isSaving = true
    }

    private func request(_ target: PendingOpen) {
        if model.isDirty { pendingOpen = target } else { perform(target) }
    }

    private func perform(_ target: PendingOpen) {
        pendingOpen = nil
        switch target {
        case .new: model.startNew()
        case .saved(let name): model.open(name)
        case .importing: isImporting = true
        }
    }
}

// MARK: - The selected element

private struct TemplateRuleEditor: View {
    @Bindable var model: NotesTemplateEditorModel

    private var id: String { model.selectedID }
    private var rule: NotesTemplateDraft.Rule { model.draft.rule(id) }

    var body: some View {
        let element = NotesTemplateElement.element(id)
        Form {
            Section {
                LabeledContent("In Notes") { code(element?.sample ?? "") }
                LabeledContent("In Markdown") {
                    if rule.mode == .omit {
                        Text("Left out").foregroundStyle(.secondary)
                    } else {
                        code(model.draft.preview(of: id))
                    }
                }
            } header: {
                VStack(alignment: .leading, spacing: 4) {
                    Label(element?.name ?? id, systemImage: element?.symbol ?? "questionmark")
                        .font(.title2.bold())
                        .foregroundStyle(.primary)
                    Text(element?.summary ?? "").foregroundStyle(.secondary)
                    HStack {
                        Text(id).font(.caption.monospaced()).textSelection(.enabled)
                        Spacer()
                        if model.draft.isChanged(id) {
                            Button("Reset") { model.draft.reset(id) }
                                .help("Go back to the standard rule")
                        }
                        Button("Copy Rule") { model.copy(model.draft.ruleJSON(id), notice: "Rule copied") }
                            .help("Copy this rule as JSON")
                    }
                    .buttonStyle(.link)
                    .font(.callout)
                }
                .textCase(nil)
                .padding(.bottom, 4)
            }

            Section {
                Picker(
                    "Written as",
                    selection: Binding(get: { rule.mode }, set: { model.draft.setMode($0, of: id) })
                ) {
                    ForEach(NotesTemplateDraft.Mode.allCases) { Text($0.title).tag($0) }
                }
                Text(rule.mode.help).font(.callout).foregroundStyle(.secondary)
                switch rule.mode {
                case .wrap:
                    field("Before the content", \.before)
                    field("After the content", \.after)
                case .linePrefix:
                    field("Start of every line", \.value)
                case .pattern:
                    field("Replacement", \.value)
                case .plain, .omit:
                    EmptyView()
                }
                if [.wrap, .linePrefix, .pattern].contains(rule.mode) { variables }
            }

            if id.hasPrefix("block.") || id == "paragraph.quote" {
                Section {
                    Picker(
                        "Space between neighbors",
                        selection: Binding(
                            get: { rule.join ?? "paragraph" },
                            set: { model.draft.rules[id]?.join = $0 }
                        )
                    ) {
                        Text("Blank Line").tag("paragraph")
                        Text("Single Line Break").tag("line")
                    }
                } footer: {
                    Text("Between two of these in a row, such as list items.")
                }
            }

            if id == "attachment.url.image" {
                Section {
                    Toggle(
                        "Turn image links into Markdown images",
                        isOn: Binding(
                            get: { model.draft.richLinkImages },
                            set: { model.draft.setRichLinkImages($0) }
                        )
                    )
                    Toggle(
                        "Use the italic paragraph after it as the image's description",
                        isOn: Binding(
                            get: { model.draft.captionFromItalicParagraph },
                            set: { model.draft.setCaptionFromItalicParagraph($0) }
                        )
                    )
                } footer: {
                    Text(
                        "This is for link cards whose address ends in an image extension. The italic paragraph itself is then left out."
                    )
                }
            }

            if id.hasPrefix("inline.") { formattingOrder }
        }
        .formStyle(.grouped)
    }

    private func code(_ text: String) -> some View {
        Text(text.isEmpty ? "Empty" : text)
            .font(.body.monospaced())
            .foregroundStyle(text.isEmpty ? .secondary : .primary)
            .multilineTextAlignment(.leading)
            .textSelection(.enabled)
    }

    private func field(_ title: String, _ path: WritableKeyPath<NotesTemplateDraft.Rule, String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
            TemplateTextView(
                text: Binding(
                    get: { rule[keyPath: path] },
                    set: { model.draft.rules[id]?[keyPath: path] = $0 }
                ),
                label: title,
                insertion: model.insertion
            )
            // A new text view for each element, so that one element's undo can't change another's rule.
            .id("\(id) \(rule.mode.rawValue) \(title)")
            .frame(height: 52)
            .clipShape(.rect(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.separator) }
        }
    }

    private var variables: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Insert a variable").font(.callout).foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 6)], alignment: .leading, spacing: 6) {
                ForEach(Self.variableNames, id: \.self) { name in
                    Button(name) { insert("{{\(name)}}") }
                        .font(.caption.monospaced())
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("{{\(name)}}")
                }
            }
        }
    }

    /// The order the documentation lists them in: the common ones first.
    private static let variableNames = [
        "content", "title", "id", "uuid", "folder", "account", "created", "modified", "tags", "index", "checked",
        "url", "path", "alt", "caption", "filename", "kind", "uti", "color", "highlight", "exportStem",
    ]

    /// Puts a variable at the insertion point, or at the end of the last field when none has been used.
    private func insert(_ token: String) {
        if model.insertion.insert(token) { return }
        switch rule.mode {
        case .wrap: model.draft.rules[id]?.after += token
        case .linePrefix, .pattern: model.draft.rules[id]?.value += token
        case .plain, .omit: break
        }
    }

    private static let orderNames = [
        "superscript": "Superscript", "subscript": "Subscript", "highlight": "Highlight",
        "strikethrough": "Strikethrough", "underline": "Underline", "italic": "Italic", "bold": "Bold",
        "color": "Text color", "link": "Link",
    ]

    private var formattingOrder: some View {
        let order = model.draft.inlineOrder
        let current = id.split(separator: ".").dropFirst().first.map(String.init)
        return Section {
            ForEach(Array(order.enumerated()), id: \.element) { index, name in
                let title = Self.orderNames[name] ?? name
                HStack {
                    Text("\(index + 1).").foregroundStyle(.secondary).monospacedDigit()
                    Text(title).fontWeight(name == current ? .semibold : .regular)
                    Spacer()
                    Button("Move \(title) Earlier", systemImage: "chevron.up") {
                        model.draft.moveInlineFormat(name, by: -1)
                    }
                    .disabled(index == 0)
                    Button("Move \(title) Later", systemImage: "chevron.down") {
                        model.draft.moveInlineFormat(name, by: 1)
                    }
                    .disabled(index == order.count - 1)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
            }
            if model.draft.isOrderChanged {
                Button("Reset Order") { model.draft.resetOrder() }
            }
        } header: {
            Text("Order of Text Formatting")
        } footer: {
            Text("The first is closest to the text. The last goes around all the others.")
        }
    }
}

// MARK: - Preview

private struct TemplatePreview: View {
    @Bindable var model: NotesTemplateEditorModel

    var body: some View {
        VSplitView {
            TemplateSampleNote(model: model)
                .frame(minHeight: 140, idealHeight: 320, maxHeight: .infinity)
            VStack(spacing: 0) {
                Picker("Show", selection: $model.output) {
                    ForEach(NotesTemplateEditorModel.Output.allCases) { output in
                        Text(output == .changes ? "Changes (\(changeCount))" : output.rawValue).tag(output)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(10)
                Divider()
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                actions.padding(.horizontal, 12).padding(.vertical, 8)
            }
            .frame(minHeight: 200, idealHeight: 380, maxHeight: .infinity)
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var changeCount: Int { model.draft.changedIDs.count + (model.draft.isOrderChanged ? 1 : 0) }

    @ViewBuilder private var content: some View {
        switch model.output {
        case .markdown:
            ScrollView {
                Text(model.markdown)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
        case .json:
            TemplateTextView(
                text: Binding(
                    get: { model.jsonText },
                    set: {
                        model.jsonText = $0
                        model.isEditingJSON = true
                    }
                ),
                label: "Template JSON"
            )
        case .changes:
            changes
        }
    }

    @ViewBuilder private var changes: some View {
        if changeCount == 0 {
            ContentUnavailableView(
                "Nothing Changed Yet",
                systemImage: "checkmark.circle",
                description: Text("Every element exports as standard Markdown. Pick one on the left to change it.")
            )
        } else {
            List {
                ForEach(model.draft.changedIDs, id: \.self) { id in
                    change(
                        NotesTemplateElement.element(id)?.name ?? id,
                        standard: NotesTemplateDraft.standard.rule(id).summary,
                        yours: model.draft.rule(id).summary,
                        open: { model.selection = id },
                        reset: { model.draft.reset(id) }
                    )
                }
                if model.draft.isOrderChanged {
                    change(
                        "Order of text formatting",
                        standard: NotesTemplateDraft.standard.inlineOrder.joined(separator: " → "),
                        yours: model.draft.inlineOrder.joined(separator: " → "),
                        open: { model.selection = "inline.bold" },
                        reset: { model.draft.resetOrder() }
                    )
                }
            }
        }
    }

    private func change(
        _ title: String,
        standard: String,
        yours: String,
        open: @escaping () -> Void,
        reset: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Button(title, action: open).fontWeight(.semibold)
                Spacer()
                Button("Reset", action: reset).accessibilityLabel("Reset \(title)")
            }
            .buttonStyle(.link)
            LabeledContent("Standard") { Text(standard).monospaced() }
            LabeledContent("Yours") { Text(yours).monospaced() }
        }
        .font(.callout)
        .padding(.vertical, 4)
    }

    private var actions: some View {
        HStack {
            if let problem = model.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    .help(problem)
            } else if let notice = model.notice {
                Text(notice).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            switch model.output {
            case .markdown:
                Button("Copy") { model.copy(model.markdown, notice: "Markdown copied") }
            case .json:
                Toggle("All Rules", isOn: $model.showsFullJSON)
                    .toggleStyle(.checkbox)
                    .help("Show all \(NotesTemplates.ruleIDs.count) rules, not only the ones you changed")
                Button("Copy") { model.copy(model.jsonText, notice: "JSON copied") }
                Button("Export…", action: exportJSON)
                Button("Apply") { model.applyJSON() }.disabled(!model.isEditingJSON)
            case .changes:
                EmptyView()
            }
        }
        .font(.callout)
        .controlSize(.small)
        .frame(minHeight: 22)
    }

    private func exportJSON() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = NotesTemplateDraft.slug(for: model.draft.name) + ".json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try Data(model.jsonText.utf8).write(to: url, options: .atomic)
            model.show("Exported “\(url.lastPathComponent)”")
        } catch {
            model.errorMessage = error.localizedDescription
        }
    }
}

/// The renderer's sample note, drawn about as Notes draws it. Clicking a paragraph, styled text or an
/// attachment selects the rule that writes it.
private struct TemplateSampleNote: View {
    @Bindable var model: NotesTemplateEditorModel

    private struct Row: Identifiable {
        let id: Int
        let ruleID: String
        let style: String
        let text: AttributedString
        let marker: String
    }

    private static let scheme = "imcp-template-rule"
    private static let attachments = [
        "attachment.url.image", "attachment.image", "attachment.table", "attachment.drawing.paper", "attachment.pdf",
    ]
    private static let rows: [Row] = {
        let blocks = NotesTemplateExporter.sampleRecord()["blocks"] as? [[String: Any]] ?? []
        return blocks.enumerated().compactMap { index, block in
            let runs = block["runs"] as? [[String: Any]] ?? []
            // The link card is among the attachments below.
            guard !runs.contains(where: { $0["attachmentMarker"] as? Bool == true }) else { return nil }
            let style = block["style"] as? String ?? "body"
            let isChecked = block["checked"] as? Bool ?? false
            let isQuote = block["blockQuote"] as? Bool ?? false
            let ruleID: String
            let marker: String
            switch style {
            case "monospaced": (ruleID, marker) = ("block.code", "")
            case "checklist":
                ruleID = isChecked ? "block.checklist.checked" : "block.checklist.unchecked"
                marker = isChecked ? "●" : "○"
            case "bulleted": (ruleID, marker) = ("block.bulleted", "•")
            case "dashed": (ruleID, marker) = ("block.dashed", "–")
            case "numbered": (ruleID, marker) = ("block.numbered", "1.")
            default: (ruleID, marker) = (isQuote ? "paragraph.quote" : "block.\(style)", "")
            }
            return Row(
                id: index,
                ruleID: ruleID,
                style: isQuote ? "quote" : style,
                text: runs.reduce(into: AttributedString()) { $0 += styled($1) },
                marker: marker
            )
        }
    }()

    private static func styled(_ run: [String: Any]) -> AttributedString {
        var text = AttributedString(run["text"] as? String ?? "")
        var rule: String?
        var traits: InlinePresentationIntent = []
        if run["bold"] as? Bool == true {
            traits.insert(.stronglyEmphasized)
            rule = "inline.bold"
        }
        if run["italic"] as? Bool == true {
            traits.insert(.emphasized)
            rule = "inline.italic"
        }
        if !traits.isEmpty { text.inlinePresentationIntent = traits }
        if run["underlined"] as? Bool == true {
            text.underlineStyle = .single
            rule = "inline.underline"
        }
        if run["strikethrough"] as? Bool == true {
            text.strikethroughStyle = .single
            rule = "inline.strikethrough"
        }
        if let position = run["superscript"] as? Int {
            text.baselineOffset = position > 0 ? 5 : -3
            text.font = .caption
            rule = position > 0 ? "inline.superscript" : "inline.subscript"
        }
        var color = Color.primary
        if run["color"] != nil {
            color = .blue
            rule = "inline.color"
        }
        if run["link"] != nil {
            text.underlineStyle = .single
            rule = "inline.link"
        }
        if let highlight = run["highlight"] as? String {
            text.backgroundColor = .blue.opacity(0.2)
            rule = "inline.highlight.\(highlight.lowercased())"
        }
        if let rule {
            text.link = URL(string: "\(scheme):\(rule)")
            // A link is drawn in the accent color unless it is told otherwise.
            text.foregroundColor = color
        }
        return text
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Self.rows) { row($0) }
                HStack(spacing: 6) {
                    ForEach(Self.attachments, id: \.self) { id in
                        if let element = NotesTemplateElement.element(id) {
                            Button(element.name, systemImage: element.symbol) { model.selection = id }
                                .buttonStyle(.bordered)
                                .tint(model.selection == id ? .yellow : nil)
                        }
                    }
                }
                .labelStyle(.iconOnly)
                .padding(.top, 8)
                .padding(.horizontal, 6)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .environment(
            \.openURL,
            OpenURLAction { url in
                guard url.scheme == Self.scheme else { return .discarded }
                model.selection = String(url.absoluteString.dropFirst(Self.scheme.count + 1))
                return .handled
            }
        )
        .accessibilityLabel("Sample note")
    }

    private func row(_ row: Row) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if row.style == "quote" { Rectangle().fill(.tertiary).frame(width: 3, height: 18) }
            if !row.marker.isEmpty {
                Text(row.marker).foregroundStyle(row.marker == "●" ? .yellow : .secondary).frame(width: 16)
            }
            Text(row.text).font(font(row.style))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(model.selection == row.ruleID ? Color.yellow.opacity(0.2) : .clear, in: .rect(cornerRadius: 5))
        .contentShape(.rect)
        .onTapGesture { model.selection = row.ruleID }
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Selects this element")
    }

    private func font(_ style: String) -> Font {
        switch style {
        case "title": .title.bold()
        case "heading": .title2.bold()
        case "subheading": .title3.bold()
        case "monospaced": .body.monospaced()
        default: .body
        }
    }
}

// MARK: - Sheets

private struct TemplateSaveSheet: View {
    @Bindable var model: NotesTemplateEditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""

    private var isValid: Bool {
        NotesTemplates.validName(name) != nil && name != NotesTemplates.standardName
    }
    /// Saving over the template that is open is an ordinary save. Any other one asks first, on the button.
    private var replacesAnother: Bool { model.isTaken(name) && name != model.openName }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    TextField("Title", text: $model.draft.name)
                    TextField("Description", text: $model.draft.description)
                    TextField("Name", text: $name).font(.body.monospaced())
                } header: {
                    Text("Save Template")
                } footer: {
                    if !isValid {
                        Text(
                            "Use up to 64 lowercase letters, numbers, hyphens or underscores, starting with a letter or number. “standard-markdown” is built in."
                        )
                    } else if replacesAnother {
                        Text("“\(name)” already exists. Replacing it can't be undone.").foregroundStyle(.red)
                    } else {
                        Text("AI apps use the name to export notes with this template.")
                    }
                }
            }
            .formStyle(.grouped)
            if let error = model.errorMessage {
                Text(error).font(.callout).foregroundStyle(.red).padding(.horizontal, 20)
            }
            HStack {
                Button("Copy for an AI App") {
                    model.copy(model.draft.prompt(savingAs: name), notice: "Copied for an AI app")
                    dismiss()
                }
                .disabled(!isValid)
                .help("Copy a message that asks an AI app to save this exact template")
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(replacesAnother ? "Replace" : "Save", role: replacesAnother ? .destructive : nil) {
                    if model.save(as: name, replacing: model.isTaken(name)) { dismiss() }
                }
                .keyboardShortcut(replacesAnother ? nil : .defaultAction)
                .disabled(!isValid || model.problem != nil)
            }
            .padding(20)
        }
        .frame(width: 480)
        .onAppear { name = model.suggestedName }
        .onDisappear { model.errorMessage = nil }
    }
}

/// Finds an element by its name, its rule's ID, or what its rule writes.
private struct TemplateElementFinder: View {
    @Bindable var model: NotesTemplateEditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var highlighted: String?
    @FocusState private var isFocused: Bool

    private var matches: [NotesTemplateElement] {
        let needle = query.trimmingCharacters(in: .whitespaces)
        return NotesTemplateElement.all.filter {
            needle.isEmpty || NotesTemplateEditorModel.matches($0, needle, in: model.draft)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            TextField("Find an element, a rule or its text", text: $query)
                .textFieldStyle(.plain)
                .font(.title3)
                .focused($isFocused)
                .padding(14)
                .onSubmit { choose(highlighted ?? matches.first?.id) }
                .onKeyPress(.downArrow) { move(by: 1) }
                .onKeyPress(.upArrow) { move(by: -1) }
            Divider()
            ScrollViewReader { proxy in
                List(matches, selection: $highlighted) { element in
                    HStack {
                        Label(element.name, systemImage: element.symbol)
                        Spacer()
                        Text(model.draft.rule(element.id).summary)
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .contentShape(.rect)
                    .onTapGesture { choose(element.id) }
                }
                .onChange(of: highlighted) { _, id in proxy.scrollTo(id) }
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
        .frame(width: 480, height: 420)
        .onAppear {
            isFocused = true
            highlighted = matches.first?.id
        }
        .onChange(of: query) { highlighted = matches.first?.id }
    }

    private func move(by offset: Int) -> KeyPress.Result {
        let ids = matches.map(\.id)
        guard !ids.isEmpty else { return .handled }
        let index = highlighted.flatMap(ids.firstIndex(of:)) ?? (offset > 0 ? -1 : ids.count)
        highlighted = ids[min(max(index + offset, 0), ids.count - 1)]
        return .handled
    }

    private func choose(_ id: String?) {
        guard let id else { return }
        model.search = ""
        model.filter = .all
        model.selection = id
        dismiss()
    }
}

// MARK: - Plain text

/// Remembers which syntax field the person used last, so that a variable goes to its insertion point.
@MainActor
final class TemplateTextInsertion {
    fileprivate weak var textView: NSTextView?

    func insert(_ text: String) -> Bool {
        guard let textView, textView.window != nil else { return false }
        textView.window?.makeFirstResponder(textView)
        textView.insertText(text, replacementRange: textView.selectedRange())
        return true
    }
}

/// An editable text view that keeps exactly what is typed. SwiftUI's text views follow the Mac's smart quotes
/// and dashes, which would turn a rule's `"` or `--` into something else.
private struct TemplateTextView: NSViewRepresentable {
    @Binding var text: String
    let label: String
    var insertion: TemplateTextInsertion?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.borderType = .noBorder
        guard let textView = scrollView.documentView as? NSTextView else { return scrollView }
        textView.delegate = context.coordinator
        textView.string = text
        textView.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.textContainerInset = NSSize(width: 4, height: 6)
        textView.setAccessibilityLabel(label)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? NSTextView, textView.string != text else { return }
        textView.string = text
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: TemplateTextView

        init(_ parent: TemplateTextView) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView, textView.window?.firstResponder === textView
            else { return }
            parent.insertion?.textView = textView
        }

        /// Tab moves to the next field, as it does in a form. Option-Tab types a tab.
        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard parent.insertion != nil else { return false }
            switch selector {
            case #selector(NSResponder.insertTab(_:)):
                textView.window?.selectNextKeyView(nil)
                return true
            case #selector(NSResponder.insertBacktab(_:)):
                textView.window?.selectPreviousKeyView(nil)
                return true
            default:
                return false
            }
        }
    }
}
