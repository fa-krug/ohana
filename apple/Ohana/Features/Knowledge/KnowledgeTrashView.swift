import SwiftUI

/// *Recently Deleted*: what was put in the family's trash in the last 30 days, the latest first;
/// editors restore it or delete it for good (asked first).
struct KnowledgeTrashView: View {
    @Environment(FamilyContext.self) private var family
    @State private var state: LoadState<FilesPage> = .idle
    @State private var deleting: FilesItem?

    var body: some View {
        LoadStateView(state: state, retry: load) { page in
            if page.items.isEmpty {
                ContentUnavailableView("Nothing deleted", systemImage: "trash")
            } else {
                list(page)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .ohanaBackground(ModuleTint.knowledge)
        .navigationTitle("Recently Deleted")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: family.revision(.knowledge)) { await load() }
        .alert("Delete “\(deleting?.name ?? "")” for good?",
               isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
               presenting: deleting) { item in
            Button("Delete", role: .destructive) { change { try await $0.delete(item.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This can’t be undone.")
        }
    }

    private func list(_ page: FilesPage) -> some View {
        List {
            Section {
                ForEach(page.items) { row($0) }
                if let cursor = page.nextCursor {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .task(id: cursor) { await loadMore(cursor) }
                }
            } footer: {
                Text("Deleted for good after 30 days.")
            }
        }
        .readableWidth()
        .refreshable { await load() }
    }

    private func row(_ item: FilesItem) -> some View {
        HStack(spacing: 12) {
            TintedIcon(systemImage: item.isFolder ? "folder" : KnowledgeFileKind(path: item.name).systemImage,
                       tint: ModuleTint.knowledge, size: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(fileName: item.name)
                    .lineLimit(2)
                    .truncationMode(.middle)
                if let folder = KnowledgePath.parent(item.path) {
                    Text(verbatim: KnowledgePath.breadcrumb(folder))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let deleted = item.deletedText() {
                    Text(verbatim: deleted)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            if family.knowledgeEditable {
                Menu {
                    actions(item)
                } label: {
                    Label("More", systemImage: "ellipsis")
                        .labelStyle(.iconOnly)
                        .frame(width: 44, height: 32)
                        .contentShape(.rect)
                }
                .menuIndicator(.hidden)
                .fixedSize()
            }
        }
        .contextMenu { if family.knowledgeEditable { actions(item) } }
        .swipeActions {
            if family.knowledgeEditable {
                Button("Restore", systemImage: "arrow.uturn.backward") { change { try await $0.restore(item.id) } }
                    .tint(ModuleTint.knowledge)
            }
        }
    }

    @ViewBuilder private func actions(_ item: FilesItem) -> some View {
        Button("Restore", systemImage: "arrow.uturn.backward") { change { try await $0.restore(item.id) } }
        Button("Delete", systemImage: "trash", role: .destructive) { deleting = item }
    }

    private func change(_ work: @escaping (FilesAPI) async throws -> Void) {
        perform {
            guard let files = family.files else { return }
            try await work(files)
            family.didChange(.knowledge)
        }
    }

    private func load() async {
        guard let files = family.files else { return }
        await LoadState.run($state) { try await files.trashed() }
    }

    private func loadMore(_ cursor: String) async {
        guard let files = family.files, let next = try? await files.trashed(cursor: cursor),
              case var .loaded(page) = state, page.nextCursor == cursor else { return }
        let known = Set(page.items.map(\.id))
        page.items += next.items.filter { !known.contains($0.id) }
        page.nextCursor = next.nextCursor
        state = .loaded(page)
    }
}
