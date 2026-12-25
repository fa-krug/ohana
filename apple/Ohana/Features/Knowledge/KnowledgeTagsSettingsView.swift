import SwiftUI

/// Settings → Knowledge → Tags (`.settings(.knowledgeTags)`): the family's tags, the most used first,
/// with how many files carry each (GET /knowledge/tags). Editors add one before any file has it (*Add tag*
/// at the list's end), rename one (a tap, swipe, context menu; onto a tag there is, the two become one),
/// give one a color (context menu: Finder's palette, which Finder and Files then show) and remove one from
/// every file (confirmed); viewers read. The server answers the new list; files of a
/// folder linked on a device keep their Finder tags, which the footer says.
struct KnowledgeTagsSettingsView: View {
    @Environment(FamilyContext.self) private var family
    @State private var state: LoadState<KnowledgeTagsResponse> = .idle
    @State private var renaming: KnowledgeTagsResponse.Tag?
    @State private var newName = ""
    @State private var removing: KnowledgeTagsResponse.Tag?
    @State private var adding = false
    @State private var newTag = ""
    /// Files of a folder linked on a device that kept the tag at the last change.
    @State private var kept = 0

    /// Changes wait while what's shown is the copy on the device.
    private var canEdit: Bool { family.knowledgeEditable && !state.isSaved }

    var body: some View {
        LoadStateView(state: state, retry: load, keepsContent: true) { response in
            content(response.tags)
        }
        .ohanaBackground(ModuleTint.knowledge)
        .navigationTitle("Tags")
        .task(id: family.revision(.knowledge)) { await load() }
        .alert("Rename Tag", isPresented: shown($renaming), presenting: renaming) { tag in
            TextField("Name", text: $newName)
                .autocorrectionDisabled()
            Button("Rename") { rename(tag) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Every file with this tag gets the new name. Renamed to a tag there is, the two become one.")
        }
        .alert(Text("Remove the tag “\(removing?.tag ?? "")”?"), isPresented: shown($removing),
               presenting: removing) { tag in
            Button("Remove", role: .destructive) { remove(tag) }
            Button("Cancel", role: .cancel) {}
        } message: { tag in
            switch KnowledgeTagRemoval(count: tag.count) {
            case .unused: Text("No file has it: it only leaves the list.")
            case let .fromFiles(count): Text("It’s taken off \(count) files. The files stay.")
            }
        }
        .alert("New Tag", isPresented: $adding) {
            TextField("Name", text: $newTag)
                .autocorrectionDisabled()
            Button("Add", action: add)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It’s offered when files are tagged, before any file has it.")
        }
    }

    @ViewBuilder
    private func content(_ tags: [KnowledgeTagsResponse.Tag]) -> some View {
        if tags.isEmpty {
            ContentUnavailableView {
                Label("No tags", systemImage: "tag")
            } description: {
                if canEdit { Text("Add the tags the family’s files are sorted by.") }
            } actions: {
                if canEdit { Button("Add tag", systemImage: "plus", action: startAdding) }
            }
        } else {
            Form {
                Section {
                    ForEach(tags, id: \.tag) { row($0) }
                    if canEdit {
                        Button("Add tag", systemImage: "plus", action: startAdding)
                    }
                } footer: {
                    if kept > 0 {
                        Text("\(kept) files in linked folders keep the tag.")
                    }
                }
            }
            .formStyle(.grouped)
            .readableWidth()
            .scrollContentBackground(.hidden)
            .refreshable { await load() }
        }
    }

    @ViewBuilder
    private func row(_ tag: KnowledgeTagsResponse.Tag) -> some View {
        let label = LabeledContent {
            if tag.count > 0 { Text(tag.count, format: .number) } else { Text("No files") }
        } label: {
            Label { Text(verbatim: tag.tag) } icon: { KnowledgeTagIcon(color: tag.color).accessibilityHidden(true) }
        }
        if canEdit {
            Button { startRenaming(tag) } label: { label.contentShape(.rect) }
                .buttonStyle(.plain)
                .swipeActions(edge: .trailing) {
                    SwipeDeleteButton("Remove") { removing = tag }
                    Button("Rename", systemImage: "pencil") { startRenaming(tag) }
                }
                .contextMenu {
                    Button("Rename", systemImage: "pencil") { startRenaming(tag) }
                    KnowledgeTagColorMenu(current: tag.color) { color(tag, $0) }
                    Button("Remove", systemImage: "trash", role: .destructive) { removing = tag }
                }
        } else {
            label
        }
    }

    private func shown<T>(_ item: Binding<T?>) -> Binding<Bool> {
        Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
    }

    private func load() async {
        await LoadState.run($state.animatingReloads(), family.api.knowledgeTags())
    }

    private func startRenaming(_ tag: KnowledgeTagsResponse.Tag) {
        newName = tag.tag
        renaming = tag
    }

    private func startAdding() {
        newTag = ""
        adding = true
    }

    private func add() {
        guard let tag = KnowledgeTagAdd.target(newTag, existing: state.value?.tags.map(\.tag) ?? []) else { return }
        change { try await family.api.addKnowledgeTag(tag) }
    }

    private func rename(_ tag: KnowledgeTagsResponse.Tag) {
        guard let name = KnowledgeTagRename.target(newName, from: tag.tag) else { return }
        change { try await family.api.renameKnowledgeTag(tag.tag, to: name) }
    }

    private func color(_ tag: KnowledgeTagsResponse.Tag, _ color: TagColor?) {
        guard color != tag.color else { return }
        change { try await family.api.colorKnowledgeTag(tag.tag, color) }
    }

    private func remove(_ tag: KnowledgeTagsResponse.Tag) {
        change { try await family.api.removeKnowledgeTag(tag.tag) }
    }

    /// The server's new list at once; the other screens hear of it.
    private func change(_ request: @escaping () async throws -> KnowledgeTagsChange) {
        perform {
            let answer = try await request()
            kept = answer.kept
            withAnimation(Motion.change) { state = .loaded(KnowledgeTagsResponse(tags: answer.tags)) }
            family.didChange(.knowledge)
        }
    }
}

/// The settings' row to the tags page, with how many there are (the copy on the device first).
struct KnowledgeTagsLink: View {
    @Environment(FamilyContext.self) private var family
    @State private var count: Int?

    var body: some View {
        NavigationLink {
            KnowledgeTagsSettingsView().shellPageItems()
        } label: {
            LabeledContent {
                if let count { Text(count, format: .number) }
            } label: {
                Label("Tags", systemImage: "tag")
            }
        }
        .task(id: family.revision(.knowledge)) {
            let get = family.api.knowledgeTags()
            if count == nil, let saved = await get.savedOffMain() { count = saved.value.tags.count }
            if let tags = try? await get.fetch() { count = tags.tags.count }
        }
    }
}

/// Adding a tag before any file has it.
nonisolated enum KnowledgeTagAdd {
    /// The name typed, cleaned as a tag; nil when there is nothing to add (blank, too long, listed already).
    static func target(_ typed: String, existing: [String]) -> String? {
        guard let name = KnowledgeTags.cleaned([typed]).first, !existing.contains(name) else { return nil }
        return name
    }
}

/// What removing a tag does, for the question before it.
nonisolated enum KnowledgeTagRemoval: Equatable {
    /// No file has it (added in the settings, or its files gone): it only leaves the list.
    case unused
    /// It's taken off this many files.
    case fromFiles(Int)

    init(count: Int) {
        self = count > 0 ? .fromFiles(count) : .unused
    }
}

/// Renaming a tag.
nonisolated enum KnowledgeTagRename {
    /// The name typed, cleaned as a tag; nil when there is nothing to rename (blank, too long, the same).
    static func target(_ typed: String, from old: String) -> String? {
        guard let name = KnowledgeTags.cleaned([typed]).first, name != old else { return nil }
        return name
    }
}
