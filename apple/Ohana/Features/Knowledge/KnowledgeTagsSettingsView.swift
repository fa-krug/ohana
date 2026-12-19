import SwiftUI

/// Settings → Knowledge → Tags (`.settings(.knowledgeTags)`): the family's tags, the most used first,
/// with how many files carry each (GET /knowledge/tags). Editors rename one (a tap, swipe, context menu;
/// onto a tag there is, the two become one) and remove one from every file (confirmed); viewers read.
/// The server answers the new list; files of a folder linked on a device keep their Finder tags, which
/// the footer says.
struct KnowledgeTagsSettingsView: View {
    @Environment(FamilyContext.self) private var family
    @State private var state: LoadState<KnowledgeTagsResponse> = .idle
    @State private var renaming: KnowledgeTagsResponse.Tag?
    @State private var newName = ""
    @State private var removing: KnowledgeTagsResponse.Tag?
    /// Files of a folder linked on a device that kept the tag at the last change.
    @State private var kept = 0

    /// Changes wait while what's shown is the copy on the device.
    private var canEdit: Bool { family.knowledgeEditable && !state.isSaved }

    var body: some View {
        LoadStateView(state: state, retry: load) { response in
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
            Text("It’s taken off \(tag.count) files. The files stay.")
        }
    }

    @ViewBuilder
    private func content(_ tags: [KnowledgeTagsResponse.Tag]) -> some View {
        if tags.isEmpty {
            ContentUnavailableView("No tags", systemImage: "tag")
        } else {
            Form {
                Section {
                    ForEach(tags, id: \.tag) { row($0) }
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
            Text(tag.count, format: .number)
        } label: {
            Label { Text(verbatim: tag.tag) } icon: { Image(systemName: "tag").accessibilityHidden(true) }
        }
        if canEdit {
            Button { startRenaming(tag) } label: { label.contentShape(.rect) }
                .buttonStyle(.plain)
                .swipeActions(edge: .trailing) {
                    Button("Remove", systemImage: "trash", role: .destructive) { removing = tag }
                }
                .contextMenu {
                    Button("Rename", systemImage: "pencil") { startRenaming(tag) }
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
        await LoadState.run($state, family.api.knowledgeTags())
    }

    private func startRenaming(_ tag: KnowledgeTagsResponse.Tag) {
        newName = tag.tag
        renaming = tag
    }

    private func rename(_ tag: KnowledgeTagsResponse.Tag) {
        guard let name = KnowledgeTagRename.target(newName, from: tag.tag) else { return }
        change { try await family.api.renameKnowledgeTag(tag.tag, to: name) }
    }

    private func remove(_ tag: KnowledgeTagsResponse.Tag) {
        change { try await family.api.removeKnowledgeTag(tag.tag) }
    }

    /// The server's new list at once; the other screens hear of it.
    private func change(_ request: @escaping () async throws -> KnowledgeTagsChange) {
        perform {
            let answer = try await request()
            kept = answer.kept
            withAnimation { state = .loaded(KnowledgeTagsResponse(tags: answer.tags)) }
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

/// Renaming a tag.
nonisolated enum KnowledgeTagRename {
    /// The name typed, cleaned as a tag; nil when there is nothing to rename (blank, too long, the same).
    static func target(_ typed: String, from old: String) -> String? {
        guard let name = KnowledgeTags.cleaned([typed]).first, name != old else { return nil }
        return name
    }
}
