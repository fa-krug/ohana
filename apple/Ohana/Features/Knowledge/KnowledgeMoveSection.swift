import SwiftUI

/// Settings → Knowledge while a folder is still linked on this device and the server keeps the family's
/// files: *Move to the Server* (asked first, with what happens to the originals and the server's
/// backup), its progress, and what stayed in the folder. A viewer only gives the folder up.
struct KnowledgeMoveSection: View {
    let indexer: KnowledgeIndexer
    /// Nil for viewers.
    let server: KnowledgeServerFiles?
    let backup: KnowledgeStatusInfo.Backup?

    @State private var folder: KnowledgeFolder.State = .none
    @State private var asking = false
    @State private var removing = false

    private var move: FolderMove? { server?.move }
    private var job: FolderMove.Job? { move?.job }

    var body: some View {
        Group {
            if folder != .none {
                section
            } else if move?.finished == true {
                Section("Linked Folder") {
                    Label("Everything is on the server now.", systemImage: "checkmark.circle").foregroundStyle(.green)
                }
            }
        }
        .task(id: move?.finished) { await refresh() }
        .onChange(of: indexer.phase) { Task { await refresh() } }
        .onChange(of: move?.running) { Task { await refresh() } }
    }

    private var section: some View {
        Section {
            switch folder {
            case let .linked(url, _):
                KnowledgeFolderLabel(url: url)
                if let move { progress(move) }
                if move != nil { buttons }
            case .missing, .replaced, .none:
                Label("The folder can’t be found any more.", systemImage: "folder.badge.questionmark")
                    .foregroundStyle(.orange)
            }
            Button("Remove from This Device", role: .destructive) { removing = true }
        } header: {
            Text("Linked Folder")
        } footer: {
            if job == nil, indexer.folder.isMoved {
                Text("The family’s files are on the server now. What is left in this folder can still be moved.")
            }
        }
        .alert("Move this folder’s files to the server?", isPresented: $asking) {
            Button("Move to the Server", action: start)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(verbatim: Self.warning(backup))
        }
        .alert("Stop reading this folder on this device?", isPresented: $removing) {
            Button("Remove from This Device", role: .destructive, action: remove)
            Button("Cancel", role: .cancel) {}
        }
    }

    /// What the user has to know before the originals go.
    static func warning(_ backup: KnowledgeStatusInfo.Backup?) -> String {
        var lines = [
            String(localized: "Each original goes to the Trash once the server has confirmed the file."),
            String(localized: "A shared iCloud folder empties for everyone who has it.")
        ]
        if backup?.configured == true {
            lines.append(String(localized: """
                Keep the Trash until Ohana shows here that the import is backed up.
                """))
        } else {
            lines.append(String(localized: "This server has no backup: if it fails, the files are gone."))
        }
        return lines.joined(separator: "\n\n")
    }

    @ViewBuilder private func progress(_ move: FolderMove) -> some View {
        if let job = move.job {
            if job.stage == .moving {
                ProgressView(value: Double(move.done), total: Double(max(job.total, 1))) {
                    Text("Moving to the server")
                } currentValueLabel: {
                    Text("\(move.done) of \(job.total)")
                }
            } else if move.remaining > 0 {
                LabeledContent("Still in the folder") { Text(move.remaining, format: .number) }
            }
            if let waiting = move.waiting {
                Label(waiting, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            KnowledgeLeftList(left: move.left)
        }
    }

    @ViewBuilder private var buttons: some View {
        switch job?.stage {
        case .none:
            Button("Move to the Server") { asking = true }
        case .moving:
            Button("Stop") { Task { await move?.pause() } }
        case .paused:
            Button("Continue", action: start)
        case .left:
            Button("Try Again", action: start)
        }
    }

    private func refresh() async {
        folder = indexer.folder.state()
        await move?.look()
    }

    private func start() {
        perform { try await server?.startMove() }
    }

    private func remove() {
        Task {
            await move?.forget()
            await indexer.unlink()
            await refresh()
        }
    }
}
