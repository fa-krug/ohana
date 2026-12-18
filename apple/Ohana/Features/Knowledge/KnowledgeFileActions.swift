import SwiftUI

/// What an editor does to a document's file on the server (rename, move, tag, move to the trash) and
/// where it shows on this device: the menu's items (`KnowledgeFileMenu`) set what is asked for, the page
/// shows the alerts and sheets (`.knowledgeFileActions`).
@Observable
final class KnowledgeFileActions {
    struct Target: Identifiable {
        let node: String
        let name: String
        let path: String
        let tags: [String]

        var id: String { node }

        init?(_ document: KnowledgeDocumentSummary) {
            guard let node = document.nodeId else { return nil }
            self.node = node
            name = document.name
            path = document.path
            tags = document.tags
        }
    }

    var renaming: Target?
    var newName = ""
    var moving: Target?
    var tagging: Target?
    var trashing: Target?
    /// Its versions are shown.
    var showsHistory = false
    /// It's in the trash: the page closes and asks the server nothing more.
    private(set) var trashed = false

    func rename(_ target: Target) {
        newName = target.name
        renaming = target
    }

    func movedToTrash() {
        trashed = true
    }
}

/// The file's part of a document's More menu: *History* and *Show in Finder* / *Show in Files* for
/// everyone, the changes for editors.
struct KnowledgeFileMenu: View {
    let document: KnowledgeDocumentSummary
    let actions: KnowledgeFileActions
    @Environment(FamilyContext.self) private var family
    @State private var domains = FilesDomains.shared

    var body: some View {
        if let target = KnowledgeFileActions.Target(document) {
            Button("History", systemImage: "clock.arrow.circlepath") { actions.showsHistory = true }
            if domains.shows(familyID: family.api.familyID) { FilesShowButton(itemID: target.node) }
            if family.knowledgeEditable {
                Section {
                    Button("Rename", systemImage: "pencil") { actions.rename(target) }
                    Button("Move", systemImage: "folder") { actions.moving = target }
                    Button("Tags", systemImage: "tag") { actions.tagging = target }
                    Button("Move to Trash", systemImage: "trash", role: .destructive) { actions.trashing = target }
                }
            }
        }
    }
}

/// Shows a file or folder of the family (none: its own folder) in Finder or the Files app.
struct FilesShowButton: View {
    var itemID: String?
    @Environment(FamilyContext.self) private var family

    var body: some View {
        Button(action: show) {
            #if os(macOS)
            Label("Show in Finder", systemImage: "folder")
            #else
            Label("Show in Files", systemImage: "folder")
            #endif
        }
    }

    private func show() {
        perform { try await FilesDomains.shared.show(familyID: family.api.familyID, itemID: itemID) }
    }
}

extension View {
    /// The alerts and sheets of `actions`; moved to the trash, the page closes.
    func knowledgeFileActions(_ actions: KnowledgeFileActions) -> some View {
        modifier(KnowledgeFileActionsPresentation(actions: actions))
    }
}

private struct KnowledgeFileActionsPresentation: ViewModifier {
    @Bindable var actions: KnowledgeFileActions
    @Environment(FamilyContext.self) private var family
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        content
            .alert("Rename", isPresented: shown(\.renaming), presenting: actions.renaming) { target in
                TextField("Name", text: $actions.newName)
                Button("Rename") { rename(target) }
                Button("Cancel", role: .cancel) {}
            }
            .alert("Move “\(actions.trashing?.name ?? "")” to the trash?", isPresented: shown(\.trashing),
                   presenting: actions.trashing) { target in
                Button("Move to Trash", role: .destructive) { trash(target) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("It can be restored for 30 days.")
            }
            .sheet(item: $actions.moving) { target in
                KnowledgeFolderPicker(name: target.name) { folder in
                    try await change(target, FilesPatch(parentId: folder))
                }
            }
            .sheet(item: $actions.tagging) { target in
                KnowledgeTagsEditor(tags: target.tags) { tags in
                    try await change(target, FilesPatch(tags: tags))
                }
            }
    }

    private func shown(_ path: ReferenceWritableKeyPath<KnowledgeFileActions, KnowledgeFileActions.Target?>)
        -> Binding<Bool> {
        Binding(get: { actions[keyPath: path] != nil }, set: { if !$0 { actions[keyPath: path] = nil } })
    }

    private func change(_ target: KnowledgeFileActions.Target, _ patch: FilesPatch) async throws {
        guard let files = family.files else { return }
        try await files.update(target.node, patch)
        family.didChange(.knowledge)
    }

    private func rename(_ target: KnowledgeFileActions.Target) {
        let name = KnowledgeFileName.kept(actions.newName, extensionOf: target.name)
        guard !name.isEmpty, name != target.name else { return }
        perform {
            if let problem = FilesNameProblem(name) { throw problem }
            try await change(target, FilesPatch(name: name))
        }
    }

    private func trash(_ target: KnowledgeFileActions.Target) {
        perform {
            guard let files = family.files else { return }
            try await files.trash(target.node)
            actions.movedToTrash()
            dismiss()
            family.didChange(.knowledge)
        }
    }
}

nonisolated enum KnowledgeFileName {
    /// What the user typed as a file name: trimmed, with the file's extension when it was left out (a
    /// PDF without ".pdf" doesn't open).
    static func kept(_ typed: String, extensionOf old: String) -> String {
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        let ext = (old as NSString).pathExtension
        guard !name.isEmpty, !ext.isEmpty, (name as NSString).pathExtension.isEmpty else { return name }
        return "\(name).\(ext)"
    }
}

/// Picks one of the family's folders to move something into, or makes a new one.
struct KnowledgeFolderPicker: View {
    /// What is moved.
    let name: String
    let move: (_ folderID: String) async throws -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            page(nil)
                .navigationDestination(for: FilesItem.self) { page($0) }
        }
        .errorBanner()
        #if os(macOS)
        .frame(minWidth: 380, idealWidth: 440, minHeight: 360, idealHeight: 480)
        #endif
    }

    /// A folder (nil: the family's own). Each page has its buttons: a pushed one doesn't show the first's.
    private func page(_ folder: FilesItem?) -> some View {
        KnowledgeFolderList(folder: folder)
            .toolbar {
                if folder == nil {
                    ToolbarItem(placement: .cancellationAction) { CancelButton(hasChanges: false) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Move Here") {
                        perform {
                            try await move(folder?.id ?? FilesAPI.root)
                            dismiss()
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
    }
}

/// The folders in one folder (nil: the family's own).
private struct KnowledgeFolderList: View {
    let folder: FilesItem?
    @Environment(FamilyContext.self) private var family
    @State private var state: LoadState<[FilesItem]> = .idle
    @State private var naming = false
    @State private var newName = ""

    var body: some View {
        LoadStateView(state: state, retry: load) { folders in
            List {
                ForEach(folders) { item in
                    NavigationLink(value: item) { Label(item.name, systemImage: "folder") }
                }
                Button("New Folder", systemImage: "folder.badge.plus") {
                    newName = ""
                    naming = true
                }
            }
        }
        .navigationTitle(folder.map { Text(verbatim: $0.name) } ?? Text("Knowledge"))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task { await load() }
        .alert("New Folder", isPresented: $naming) {
            TextField("Name", text: $newName)
            Button("Create") { create() }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func load() async {
        guard let files = family.files else { return }
        await LoadState.run($state) {
            var found: [FilesItem] = []
            var cursor: String?
            repeat {
                let page = try await files.children(of: folder?.id ?? FilesAPI.root, cursor: cursor)
                found += page.items.filter(\.isFolder)
                cursor = page.items.isEmpty ? nil : page.nextCursor
            } while cursor != nil
            return found
        }
    }

    private func create() {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let files = family.files else { return }
        perform {
            if let problem = FilesNameProblem(name) { throw problem }
            _ = try await files.createFolder(name, in: folder?.id ?? FilesAPI.root)
            await load()
        }
    }
}

extension FilesItem: Hashable {
    nonisolated func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(version)
    }
}

/// A file's tags: chips to take off, the family's other tags to add, and a field for a new one.
struct KnowledgeTagsEditor: View {
    let before: [String]
    let save: ([String]) async throws -> Void
    @Environment(FamilyContext.self) private var family
    @Environment(\.dismiss) private var dismiss
    @State private var tags: [String]
    @State private var known: [String] = []
    @State private var new = ""
    @State private var saving = false

    init(tags: [String], save: @escaping ([String]) async throws -> Void) {
        before = tags
        self.save = save
        _tags = State(initialValue: tags)
    }

    /// With what is still in the field.
    private var edited: [String] { KnowledgeTags.cleaned(tags + [new]) }

    private var others: [String] {
        let current = Set(tags.map { $0.lowercased() })
        return known.filter { !current.contains($0.lowercased()) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if !tags.isEmpty {
                        chips(tags, systemImage: "xmark") { tag in tags.removeAll { $0 == tag } }
                    }
                    TextField("Add Tag", text: $new)
                        .autocorrectionDisabled()
                        .onSubmit {
                            tags = edited
                            new = ""
                        }
                }
                if !others.isEmpty {
                    Section("The Family’s Tags") {
                        chips(others, systemImage: "plus") { tags.append($0) }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Tags")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { CancelButton(hasChanges: edited != before) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: done)
                        .disabled(saving)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .discardGuard(hasChanges: edited != before)
        .errorBanner()
        .task { known = await ScanKnowledge.serverTags(family.api.knowledgeTags()) }
        #if os(macOS)
        .frame(minWidth: 380, idealWidth: 440, minHeight: 320, idealHeight: 420)
        #endif
    }

    private func chips(_ tags: [String], systemImage: String, action: @escaping (String) -> Void) -> some View {
        RecipeFlowLayout(spacing: 6) {
            ForEach(tags, id: \.self) { tag in
                Button { action(tag) } label: {
                    HStack(spacing: 4) {
                        Text(verbatim: tag).lineLimit(1)
                        Image(systemName: systemImage)
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    .font(.callout)
                    .chip()
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func done() {
        let tags = edited
        guard tags != before else { return dismiss() }
        saving = true
        perform {
            defer { saving = false }
            try await save(tags)
            dismiss()
        }
    }
}
