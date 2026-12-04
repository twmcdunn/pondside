import AppKit
import SwiftUI
import PondsideEngrave
import PondsideBridge

/// What the agents found out (docs/API.md, "Discoveries"), shown and edited
/// in Pondside: the score's `pondside-discoveries.md` and the global
/// `Discoveries.md`. Every write goes through `Discoveries.write`, the same
/// writer the agents' `discovery_note` uses, so the files keep the format the
/// agents read. Both files are watched: an agent's new entry appears at once.
@MainActor
final class DiscoveriesModel: ObservableObject {
    struct Item: Identifiable, Hashable {
        var scope: Discoveries.Scope
        var entry: Discoveries.Entry
        var id: String { Self.id(scope, entry.title) }
        static func id(_ scope: Discoveries.Scope, _ title: String) -> String { scope.rawValue + ":" + title.lowercased() }
    }

    /// The entry being edited; `original` is nil for a new one.
    struct Draft: Equatable {
        var scope: Discoveries.Scope
        var original: Discoveries.Entry?
        var title = ""
        var role = "any"
        var tags = ""
        var text = ""

        init(scope: Discoveries.Scope, entry: Discoveries.Entry?) {
            self.scope = scope
            original = entry
            if let entry {
                title = entry.title
                role = entry.role
                tags = entry.tags.joined(separator: ", ")
                text = entry.text
            }
        }

        var isDirty: Bool { self != Draft(scope: scope, entry: original) }

        var entry: Discoveries.Entry {
            Discoveries.Entry(title: title.trimmingCharacters(in: .whitespacesAndNewlines), role: role,
                              tags: tags.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty },
                              date: original?.date ?? "", text: text)
        }
    }

    @Published var query = ""
    @Published private(set) var projectEntries: [Discoveries.Entry] = []
    @Published private(set) var globalEntries: [Discoveries.Entry] = []
    @Published private(set) var selected: String?
    @Published var draft: Draft?
    @Published var message: String?

    /// The score's folder; nil shows only the global file.
    var folder: URL? {
        didSet {
            guard folder != oldValue else { return }
            watch()
            reload()
        }
    }

    private var watchers: [Discoveries.Scope: FileWatcher] = [:]
    /// A file changed while the draft had unsaved edits: reload after it.
    private var pendingReload = false

    func url(_ scope: Discoveries.Scope) -> URL? {
        switch scope {
        case .project: folder.map(Discoveries.projectURL(folder:))
        case .global: Discoveries.globalURL
        }
    }

    func entries(_ scope: Discoveries.Scope) -> [Discoveries.Entry] {
        let all = scope == .project ? projectEntries : globalEntries
        let q = query.trimmingCharacters(in: .whitespaces)
        // Newest first; a search orders by how well each matches.
        guard !q.isEmpty else { return all.reversed() }
        return Discoveries.search(all, query: q, limit: all.count).map(\.entry)
    }

    func start() {
        if watchers.isEmpty { watch() }
        reload()
    }

    func reload() {
        if draft?.isDirty == true { pendingReload = true; return }
        pendingReload = false
        projectEntries = url(.project).map(Discoveries.load) ?? []
        globalEntries = Discoveries.load(Discoveries.globalURL)
        // Keep the selection if its entry is still there.
        if let selected, let item = item(selected) {
            draft = Draft(scope: item.scope, entry: item.entry)
        } else if draft?.original != nil {
            selected = nil
            draft = nil
        }
    }

    private func item(_ id: String) -> Item? {
        if let e = projectEntries.first(where: { Item.id(.project, $0.title) == id }) { return Item(scope: .project, entry: e) }
        if let e = globalEntries.first(where: { Item.id(.global, $0.title) == id }) { return Item(scope: .global, entry: e) }
        return nil
    }

    private func watch() {
        watchers.values.forEach { $0.stop() }
        watchers = [:]
        for scope in [Discoveries.Scope.project, .global] {
            guard let url = url(scope) else { continue }
            let w = FileWatcher(url: url, interval: .milliseconds(500)) { [weak self] _ in
                Task { @MainActor in self?.reload() }
            }
            w.start()
            watchers[scope] = w
        }
    }

    // MARK: Selection and editing

    /// The list's selection; unsaved edits are offered for saving first.
    var selection: Binding<String?> {
        Binding(get: { self.selected }, set: { self.select($0) })
    }

    func select(_ id: String?) {
        guard id != selected else { return }
        guard confirmLeavingDraft() else { return }
        selected = id
        draft = id.flatMap(item).map { Draft(scope: $0.scope, entry: $0.entry) }
        message = nil
        if pendingReload { reload() }
    }

    func newEntry() {
        guard confirmLeavingDraft() else { return }
        selected = nil
        draft = Draft(scope: folder == nil ? .global : .project, entry: nil)
        message = nil
    }

    /// False when the person chose to stay on the draft.
    private func confirmLeavingDraft() -> Bool {
        guard let draft, draft.isDirty else { return true }
        let alert = NSAlert()
        alert.messageText = draft.original == nil ? "Save the new discovery?" : "Save your changes to “\(draft.original!.title)”?"
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Don’t Save")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn: return save()
        case .alertSecondButtonReturn:
            self.draft = nil
            return true
        default: return false
        }
    }

    @discardableResult
    func save() -> Bool {
        guard let draft else { return false }
        let entry = draft.entry
        guard !entry.title.isEmpty, !entry.title.contains("\n") else { message = "A discovery needs a one-line title."; return false }
        guard !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            message = "A discovery needs text. Delete removes one."
            return false
        }
        let renamed = draft.original.map { $0.title.lowercased() != entry.title.lowercased() } ?? true
        if renamed, all(draft.scope).contains(where: { $0.title.lowercased() == entry.title.lowercased() }) {
            let alert = NSAlert()
            alert.messageText = "Replace the discovery “\(entry.title)”?"
            alert.informativeText = "There is already one with that title in \(Self.name(draft.scope))."
            alert.addButton(withTitle: "Replace")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return false }
        }
        do {
            if let original = draft.original, renamed { try remove(original.title, from: draft.scope) }
            try write(entry, to: draft.scope)
        } catch {
            message = "Couldn’t save: \(error)"
            return false
        }
        finish(scope: draft.scope, title: entry.title, message: "Saved in \(Self.name(draft.scope)).")
        return true
    }

    func delete() {
        guard let draft, let original = draft.original else { self.draft = nil; return }
        let alert = NSAlert()
        alert.messageText = "Delete the discovery “\(original.title)”?"
        alert.informativeText = "The agents will no longer read it. This can’t be undone."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do { try remove(original.title, from: draft.scope) } catch { message = "Couldn’t delete: \(error)"; return }
        self.draft = nil
        selected = nil
        reload()
        message = "Deleted “\(original.title)”."
    }

    /// Moves the entry between the score's file and the global one, with any edits.
    func move() {
        guard let draft, folder != nil else { return }
        let target: Discoveries.Scope = draft.scope == .project ? .global : .project
        let entry = draft.entry
        guard !entry.title.isEmpty, !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            message = "A discovery needs a title and text."
            return
        }
        do {
            try write(entry, to: target)
            if let original = draft.original { try remove(original.title, from: draft.scope) }
        } catch {
            message = "Couldn’t move: \(error)"
            return
        }
        finish(scope: target, title: entry.title, message: "Moved to \(Self.name(target)).")
    }

    func showInFinder() {
        guard let scope = draft?.scope, let url = url(scope), FileManager.default.fileExists(atPath: url.path) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    static func name(_ scope: Discoveries.Scope) -> String {
        scope == .project ? "this score’s discoveries" : "the discoveries for all scores"
    }

    private func all(_ scope: Discoveries.Scope) -> [Discoveries.Entry] {
        scope == .project ? projectEntries : globalEntries
    }

    private func write(_ entry: Discoveries.Entry, to scope: Discoveries.Scope) throws {
        if scope == .global { try Discoveries.ensureGlobal() }
        guard let url = url(scope) else { return }
        try Discoveries.write(entry, to: url, scope: scope)
        noteOwnWrite(scope)
    }

    private func remove(_ title: String, from scope: Discoveries.Scope) throws {
        guard let url = url(scope) else { return }
        try Discoveries.write(Discoveries.Entry(title: title, text: ""), to: url, scope: scope)
        noteOwnWrite(scope)
    }

    private func noteOwnWrite(_ scope: Discoveries.Scope) {
        guard let url = url(scope), let data = try? Data(contentsOf: url) else { return }
        watchers[scope]?.noteOwnWrite(String(decoding: data, as: UTF8.self))
    }

    private func finish(scope: Discoveries.Scope, title: String, message: String) {
        draft = nil
        selected = Item.id(scope, title)
        reload()
        self.message = message
    }
}

struct DiscoveriesView: View {
    @ObservedObject var model: DiscoveriesModel

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    TextField("Search discoveries", text: $model.query)
                        .textFieldStyle(.roundedBorder)
                    Button { model.newEntry() } label: { Image(systemName: "plus") }
                        .buttonStyle(.borderless)
                        .help("New discovery")
                        .accessibilityLabel("New discovery")
                }
                .padding(8)
                List(selection: model.selection) {
                    if model.folder != nil {
                        section("This score", .project)
                    }
                    section("All scores", .global)
                }
            }
            .frame(minWidth: 220, idealWidth: 280)
            detail.frame(minWidth: 320)
        }
        .onAppear { model.start() }
    }

    @ViewBuilder private func section(_ title: String, _ scope: Discoveries.Scope) -> some View {
        let entries = model.entries(scope)
        Section(title) {
            if entries.isEmpty {
                Text(model.query.isEmpty ? "None yet" : "No matches").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(entries, id: \.title) { e in
                VStack(alignment: .leading, spacing: 2) {
                    Text(e.title).lineLimit(2)
                    Text(([e.role] + e.tags).joined(separator: " · ") + (e.date.isEmpty ? "" : " · " + e.date))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .padding(.vertical, 2)
                .tag(DiscoveriesModel.Item.id(scope, e.title))
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if let draft = model.draft {
            let binding = Binding<DiscoveriesModel.Draft>(get: { model.draft ?? draft }, set: { model.draft = $0 })
            VStack(alignment: .leading, spacing: 10) {
                TextField("Title: what goes wrong, or what works", text: binding.title)
                    .textFieldStyle(.roundedBorder)
                    .font(.body.weight(.medium))
                HStack {
                    Picker("Role", selection: binding.role) {
                        ForEach(roles(draft.role), id: \.self) { Text(Self.roleTitle($0)).tag($0) }
                    }
                    .fixedSize()
                    TextField("Tags, separated by commas", text: binding.tags)
                        .textFieldStyle(.roundedBorder)
                }
                TextEditor(text: binding.text)
                    .font(.body.monospaced())
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor)))
                    .accessibilityLabel("Discovery text: symptom, cause, fix")
                Text(draft.original == nil ? "New, in \(DiscoveriesModel.name(draft.scope))" : "In \(DiscoveriesModel.name(draft.scope))")
                    .font(.callout).foregroundStyle(.secondary)
                HStack {
                    if draft.original != nil || model.folder != nil {
                        Menu("More") {
                            if model.folder != nil {
                                Button(draft.scope == .project ? "Move to All Scores" : "Move to This Score") { model.move() }
                            }
                            if draft.original != nil {
                                Button("Show in Finder") { model.showInFinder() }
                            }
                        }
                        .fixedSize()
                        .help("Discoveries for all scores hold for LilyPond, SuperCollider and Pondside anywhere; this score’s are its own quirks")
                    }
                    Spacer()
                    Button(draft.original == nil ? "Discard" : "Delete…", role: .destructive) { model.delete() }
                    Button("Save") { model.save() }
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(!draft.isDirty)
                }
                if let message = model.message {
                    Text(message).font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(14)
        } else {
            VStack(spacing: 8) {
                Text("Choose a discovery").foregroundStyle(.secondary)
                Text("The agents note what they find out (gotchas, syntax that works, how a tool behaves) and read it before they work. Edit or delete freely.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 360)
                if let message = model.message {
                    Text(message).font(.callout).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func roles(_ current: String) -> [String] {
        let base = ["any", "graphics", "patch"]
        return base.contains(current) ? base : base + [current]
    }

    static func roleTitle(_ role: String) -> String {
        switch role {
        case "any": "Both agents"
        case "graphics": "Score agent"
        case "patch": "Patch agent"
        default: role
        }
    }
}

/// Help › Agent Discoveries with no score open: the global file only.
@MainActor
final class DiscoveriesWindowController: NSWindowController {
    static let shared = DiscoveriesWindowController()
    let model = DiscoveriesModel()

    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 560),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        window.title = "Agent Discoveries"
        window.appearance = NSAppearance(named: .darkAqua)
        window.minSize = NSSize(width: 600, height: 360)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: DiscoveriesView(model: model))
        window.setFrameAutosaveName("Pondside.discoveries")
        super.init(window: window)
    }

    required init?(coder: NSCoder) { fatalError() }

    func show() {
        model.start()
        if window?.isVisible != true { window?.center() }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}
