import SwiftUI

/// Settings → Knowledge → Inbox: the folder on this device whose files are imported (choose, change,
/// remove), how the last import went, and what couldn't be imported and why.
struct KnowledgeInboxSection: View {
    let server: KnowledgeServerFiles

    /// A folder just picked, asked about first.
    private struct Picked {
        let url: URL
        let files: Int
    }

    @State private var folder: InboxFolder.State = .none
    @State private var choosing = false
    @State private var picked: Picked?
    @State private var removing = false

    private var inbox: KnowledgeInbox { server.inbox }

    var body: some View {
        Section {
            switch folder {
            case .none:
                Button("Choose Inbox") { choosing = true }
            case .missing:
                Label("The inbox can’t be found any more.", systemImage: "folder.badge.questionmark")
                    .foregroundStyle(.orange)
                Button("Choose Again") { choosing = true }
                removeButton
            case let .chosen(url):
                KnowledgeFolderLabel(url: url, systemImage: "tray.and.arrow.down.fill")
                state
                KnowledgeLeftList(left: inbox.left)
                Button("Import Now") { Task { await server.sync(.importing) } }
                    .disabled(isImporting)
                Button("Change") { choosing = true }
                removeButton
            }
        } header: {
            Text("Inbox")
        } footer: {
            Text("Everything in this folder is imported into the family’s files, then put in the Trash.")
        }
        .task(id: inbox.revision) {
            await inbox.load()
            folder = await inbox.folder.current()
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { pick($0) }
        .alert("Import everything in “\(picked?.url.lastPathComponent ?? "")”?", isPresented: pickedShown,
               presenting: picked) { picked in
            Button("Import") {
                perform {
                    try await server.chooseInbox(picked.url)
                    AppBadge.scheduleInboxJob()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { picked in
            Text("""
                \(picked.files) files are in it now. They and all that arrive later go to the family’s files, \
                the originals to the Trash.
                """)
        }
        .alert("Stop importing from this folder?", isPresented: $removing) {
            Button("Remove from This Device", role: .destructive) { Task { await server.removeInbox() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The files in it stay.")
        }
    }

    private var pickedShown: Binding<Bool> {
        Binding(get: { picked != nil }, set: { if !$0 { picked = nil } })
    }

    private var isImporting: Bool {
        switch inbox.phase {
        case .looking, .importing: true
        case .idle, .waiting, .failed: false
        }
    }

    private var removeButton: some View {
        Button("Remove from This Device", role: .destructive) { removing = true }
    }

    @ViewBuilder private var state: some View {
        switch inbox.phase {
        case .looking:
            progressRow(Text("Looking through the folder…"))
        case let .importing(left):
            progressRow(Text("Importing: \(left) files left"))
        case let .waiting(message), let .failed(message):
            Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        case .idle:
            if let last = inbox.lastRun {
                LabeledContent("Last import") { Text(last, format: .relative(presentation: .named)) }
            }
        }
    }

    private func progressRow(_ text: Text) -> some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            text
        }
    }

    private func pick(_ result: Result<URL, any Error>) {
        perform {
            let url = try result.get()
            try await inbox.folder.check(url)
            picked = Picked(url: url, files: await Self.count(url))
        }
    }

    @concurrent
    nonisolated private static func count(_ url: URL) async -> Int {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        return ImportLook.at(url, takesEmpty: false).files.count
    }
}

/// A folder on this device: its name and where it is.
struct KnowledgeFolderLabel: View {
    let url: URL
    var systemImage = "folder.fill"

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: FileManager.default.displayName(atPath: url.path)).lineLimit(1)
                if let place = KnowledgeFolderPlace.describe(url) {
                    Text(verbatim: place)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
        } icon: {
            Image(systemName: systemImage)
                .foregroundStyle(ModuleTint.knowledge)
                .accessibilityHidden(true)
        }
    }
}

/// Files that stayed in a folder, each with its reason.
struct KnowledgeLeftList: View {
    let left: [ImportLeft]

    var body: some View {
        if !left.isEmpty {
            DisclosureGroup {
                ForEach(left) { file in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: file.path)
                            .font(.footnote)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(verbatim: file.reason)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } label: {
                Text("Files that stayed: \(left.count)")
            }
        }
    }
}
