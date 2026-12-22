import AppKit
import Foundation
import Observation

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
            // What was typed in the JSON tab stays until it is applied or discarded.
            if !isEditingJSON { refreshJSON() }
        }
    }
    var selection: String? = "block.title"
    var search = ""
    var filter = Filter.all
    var output = Output.markdown
    var showsFullJSON = false {
        didSet { if !isEditingJSON { refreshJSON() } }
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
    /// Why something didn't work, with a title that names what it was.
    var errorMessage: String?
    private(set) var errorTitle = ""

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

    var isDirty: Bool { isEditingJSON || draft != savedDraft }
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
            fail("“\(name)” didn't open", error)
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
            fail("“\(url.lastPathComponent)” wasn't imported", error)
        }
    }

    @discardableResult
    func applyJSON() -> Bool {
        do {
            draft = try NotesTemplateDraft(json: jsonText)
            refreshJSON()
            show("JSON applied")
            return true
        } catch {
            fail("Your JSON wasn't applied", error)
            return false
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

    /// Saves under `name`, with any JSON edits applied first. Returns false, with the reason in `errorMessage`, when it can't.
    func save(as name: String, replacing: Bool) -> Bool {
        if isEditingJSON, !applyJSON() { return false }
        do {
            _ = try store.save(name: name, template: draft.template(), force: replacing)
            openName = name
            savedDraft = draft
            errorMessage = nil
            reloadNames()
            show("Saved as “\(name)”")
            return true
        } catch {
            fail("The template wasn't saved", error)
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
            fail("“\(name)” wasn't deleted", error)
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

    func fail(_ title: String, _ error: Error) {
        errorTitle = title
        errorMessage = Self.message(error)
    }

    private static func message(_ error: Error) -> String {
        let text = (error as? NotesWriteError)?.errorDescription ?? error.localizedDescription
        return text.replacingOccurrences(of: "Invalid argument: ", with: "")
            .replacingOccurrences(of: "invalid template: ", with: "")
    }
}

/// Remembers which syntax field the person used last, so that a variable goes to its insertion point.
@MainActor
final class TemplateTextInsertion {
    weak var textView: NSTextView?

    func insert(_ text: String) -> Bool {
        guard let textView, textView.window != nil else { return false }
        textView.window?.makeFirstResponder(textView)
        textView.insertText(text, replacementRange: textView.selectedRange())
        return true
    }
}
