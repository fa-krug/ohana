import SwiftUI

/// Settings → Knowledge → Inbox: the folder on this device whose files are imported (choose, change,
/// remove), how it goes, and what couldn't be imported and why. While the knowledge folder linked here
/// before moves to the server (by itself, `FolderMove`), that folder with the move's progress: it is the
/// inbox once the move is over.
struct KnowledgeInboxSection: View {
    let server: KnowledgeServerFiles
    let indexer: KnowledgeIndexer

    /// A folder just picked, asked about first.
    private struct Picked {
        let url: URL
        let files: Int
    }

    @State private var folder: InboxFolder.State = .none
    /// The knowledge folder on its way to the server.
    @State private var moving: URL?
    @State private var choosing = false
    @State private var picked: Picked?
    @State private var removing = false

    private var inbox: KnowledgeInbox { server.inbox }

    var body: some View {
        Section {
            if let moving, let job = server.move.job {
                KnowledgeFolderLabel(url: moving, systemImage: "tray.and.arrow.down.fill")
                moveProgress(job)
            } else {
                chosen
            }
        } header: {
            Text("Inbox")
        } footer: {
            if moving != nil, server.move.job != nil {
                Text("""
                    The folder chosen before goes to the server: its files with their tags, the names of its \
                    subfolders becoming tags too, and what Ohana knows of them stays. Then it is the inbox.
                    """)
            } else {
                Text("""
                    Everything in this folder is imported into the family’s files, then put in the Trash. The \
                    names of its subfolders become tags.
                    """)
            }
        }
        .task(id: inbox.revision) { await refresh() }
        .onChange(of: server.move.job) { Task { await refresh() } }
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

    @ViewBuilder private var chosen: some View {
        switch folder {
        case .none:
            Button("Choose Inbox") { choosing = true }
        case .missing:
            Label("The inbox can’t be found any more.", systemImage: "folder.badge.questionmark")
                .labelStyle(.status(.orange))
            Button("Choose Again") { choosing = true }
            removeButton
        case let .chosen(url):
            KnowledgeFolderLabel(url: url, systemImage: "tray.and.arrow.down.fill")
            state
            KnowledgeLeftList(left: inbox.left)
            Button("Change") { choosing = true }
            removeButton
        }
    }

    @ViewBuilder private func moveProgress(_ job: FolderMove.Job) -> some View {
        let move = server.move
        ProgressView(value: Double(move.done), total: Double(max(job.total, 1))) {
            Text("Moving to the server")
        } currentValueLabel: {
            Text("\(move.done) of \(job.total)")
        }
        if let waiting = move.waiting {
            Label(waiting, systemImage: "exclamationmark.triangle").labelStyle(.status(.orange))
        }
    }

    private func refresh() async {
        await inbox.load()
        folder = await inbox.folder.current()
        moving = server.move.job == nil ? nil : indexer.folder.state().url
    }

    private var pickedShown: Binding<Bool> {
        Binding(get: { picked != nil }, set: { if !$0 { picked = nil } })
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
            Label(message, systemImage: "exclamationmark.triangle").labelStyle(.status(.orange))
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
