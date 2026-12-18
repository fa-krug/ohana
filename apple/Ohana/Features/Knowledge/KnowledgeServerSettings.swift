import SwiftUI

/// Settings → Knowledge with the family's files on the server: the inbox on this device, the folder
/// that is still linked here (*Move to the Server*), the files with their place in Finder / Files and
/// the server's backup, and the index with *Read with the assistant*. Viewers see the files, read-only.
struct KnowledgeServerSettings: View {
    @Environment(FamilyContext.self) private var family
    /// Nil for viewers.
    let server: KnowledgeServerFiles?
    let indexer: KnowledgeIndexer
    @State private var status: LoadState<KnowledgeStatusInfo> = .idle

    private var busy: Bool { server?.working == true || indexer.work.isActive }

    var body: some View {
        Form {
            if let server { KnowledgeInboxSection(server: server) }
            KnowledgeMoveSection(indexer: indexer, server: server, backup: status.value?.backup)
            filesSection
            if let server {
                KnowledgeScansSection(scans: server.scans)
                KnowledgeIndexSection(server: server, indexer: indexer, status: status.value, reload: loadStatus)
            }
        }
        .formStyle(.grouped)
        .readableWidth()
        .scrollContentBackground(.hidden)
        .refreshable { await loadStatus() }
        .task(id: family.revision(.knowledge)) { await loadStatus() }
        .task(id: busy) {
            // While files come in and are read and summarised, the counts change.
            while busy, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                if !Task.isCancelled { await loadStatus() }
            }
            await loadStatus()
        }
        .task(id: server?.backup.state) {
            // Until the server's backup has caught up.
            while server?.backup.state == .waiting, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                if !Task.isCancelled { await loadStatus() }
            }
        }
        .onDisappear {
            server?.backup.seen()
            server?.move.seen()
        }
    }

    private var filesSection: some View {
        Section("Files") {
            KnowledgeStatusRows(status: status) { info in
                if let files = info.files {
                    LabeledContent("On the server") {
                        Text("\(files.count) files, \(files.bytes.formatted(.byteCount(style: .file)))")
                    }
                }
                KnowledgePlaceRow()
                if let server, let backup = info.backup {
                    KnowledgeBackupRow(backup: backup, state: server.backup.state)
                }
            }
        }
    }

    private func loadStatus() async {
        await LoadState.run($status, family.api.knowledgeStatus())
        guard let info = status.value, let server else { return }
        await server.backup.check(info.backup)
        // What's left: files to read (while this device does), its uploads and the server's worker.
        let reader = server.reader
        let unread = reader.reading ? max((info.files?.unread ?? 0) - reader.unreadable.count, reader.againLeft) : 0
        indexer.work.update(remaining: unread + indexer.waiting + (info.working ?? 0),
                            atLeast: server.reader.againTotal)
    }
}

/// The family's place in Finder / the Files app on this device.
private struct KnowledgePlaceRow: View {
    @Environment(FamilyContext.self) private var family
    @State private var domains = FilesDomains.shared

    var body: some View {
        if let place = domains.record(familyID: family.api.familyID) {
            if domains.turnedOff.contains(place.id) {
                VStack(alignment: .leading, spacing: 2) {
                    LabeledContent { Text("Turned off") } label: { title }
                    #if os(iOS)
                    Text("Turn it on in the Files app, under Browse.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    #endif
                }
            } else {
                LabeledContent { FilesShowButton().labelStyle(.titleOnly) } label: { title }
            }
        }
    }

    private var title: some View {
        #if os(macOS)
        Text("In Finder")
        #else
        Text("In the Files app")
        #endif
    }
}

/// The server's own backup: never set up, when the files and the database (their names and folders) last
/// went up, why it fails; and whether what this device put in the Trash is in both yet.
private struct KnowledgeBackupRow: View {
    let backup: KnowledgeStatusInfo.Backup
    let state: ImportBackup.State

    var body: some View {
        if backup.configured, backup.lastAt != nil || backup.databaseAt != nil {
            VStack(alignment: .leading, spacing: 2) {
                Text("Server backup")
                Group {
                    Text("Files: \(Self.when(backup.lastAt))")
                    Text("Names and folders: \(Self.when(backup.databaseAt))")
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        } else {
            LabeledContent("Server backup") {
                if backup.configured { Text("None yet") } else { Text("Not set up").foregroundStyle(.orange) }
            }
        }
        if backup.configured {
            if let trouble = backup.trouble() {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        if !backup.isIncomplete { Text("Failed") }
                        if !trouble.isEmpty { Text(verbatim: trouble).font(.footnote) }
                    }
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                        .accessibilityHidden(true)
                }
                .foregroundStyle(.orange)
            }
            switch state {
            case .none:
                EmptyView()
            case .waiting:
                Label("Not fully backed up yet: keep the Trash", systemImage: "trash.slash").foregroundStyle(.orange)
            case .done:
                Label("Backed up", systemImage: "checkmark.circle").foregroundStyle(.green)
            }
        }
    }

    private static func when(_ text: String?) -> String {
        text.flatMap(Date.server)?.formatted(.relative(presentation: .named)) ?? String(localized: "not yet")
    }
}

/// Scans on this device that aren't on the server yet; only while there are some.
private struct KnowledgeScansSection: View {
    let scans: ScanOutbox

    var body: some View {
        Group {
            if !scans.waiting.isEmpty {
                Section {
                    ForEach(scans.waiting) { scan in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: scan.name).lineLimit(1).truncationMode(.middle)
                            if let error = scan.error {
                                Text(verbatim: error).font(.caption).foregroundStyle(.orange)
                            }
                        }
                    }
                    Button("Send Again") { Task { _ = await scans.flush(retry: true) } }
                        .disabled(scans.sending)
                } header: {
                    Text("Scans to send")
                } footer: {
                    if let outage = scans.outage { Text(verbatim: outage) }
                }
            }
        }
        .task { await scans.load() }
    }
}

/// The index: what's left to read and write, the counts, the family's switch, *Read Now* / *Read All*.
private struct KnowledgeIndexSection: View {
    let server: KnowledgeServerFiles
    let indexer: KnowledgeIndexer
    let status: KnowledgeStatusInfo?
    let reload: () async -> Void
    @Environment(FamilyContext.self) private var family
    @State private var chosen: Bool?
    @State private var saving = false
    @State private var askingReadAll = false

    private var unreadable: [String: KnowledgeIndexer.Unreadable] {
        indexer.unreadable.merging(server.reader.unreadable) { _, new in new }
    }

    var body: some View {
        Section {
            progress
            if let status {
                // Those this device can't read are listed below.
                KnowledgeCountRows(counts: status.counts,
                                   unread: max((status.files?.unread ?? 0) - server.reader.unreadable.count, 0))
            }
            unreadableList
            if status?.readsScans == true {
                Toggle("Read with the assistant", isOn: Binding(get: { chosen ?? (status?.aiScans == true) },
                                                                set: { turn($0) }))
                    .disabled(saving)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { readButtons }
                VStack(alignment: .leading, spacing: 8) { readButtons }
            }
            .buttonStyle(.bordered)
            .disabled(server.reader.reading)
        } header: {
            Text("Index")
        } footer: {
            if status?.readsScans == true {
                Text("""
                    With “Read with the assistant” on, the family’s AI provider gets each document’s text and every \
                    page of PDFs and pictures as an image. Off, the documents are read on your devices only.
                    """)
            }
        }
        .alert("Index everything again?", isPresented: $askingReadAll) {
            Button("Read All", action: readAll)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This device loads and reads every file again, and every summary is written anew.")
        }
    }

    @ViewBuilder private var readButtons: some View {
        Button("Read Now") { family.indexKnowledge(force: true) }
        Button("Read All") { askingReadAll = true }
    }

    @ViewBuilder private var progress: some View {
        let work = indexer.work
        if work.isActive {
            ProgressView(value: Double(work.done), total: Double(work.total)) {
                if server.reader.againLeft > 0 { Text("Reading every file again") } else { Text("Reading documents") }
            } currentValueLabel: {
                Text("\(work.done) of \(work.total)")
            }
        }
    }

    @ViewBuilder private var unreadableList: some View {
        let unreadable = unreadable
        if !unreadable.isEmpty {
            DisclosureGroup {
                ForEach(unreadable.keys.sorted(), id: \.self) { path in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: path).font(.footnote).lineLimit(1).truncationMode(.middle)
                        Text(verbatim: unreadable[path]?.reason ?? "").font(.caption).foregroundStyle(.secondary)
                    }
                }
            } label: {
                Text("Files this device can’t read: \(unreadable.count)")
            }
        }
    }

    private func turn(_ enabled: Bool) {
        chosen = enabled
        saving = true
        perform {
            defer {
                saving = false
                chosen = nil
            }
            try await family.api.setKnowledgeAIScans(enabled)
            indexer.scanSettingChanged()
            server.scanStatus.forget()
            if enabled { family.indexKnowledge(force: true) }
            await reload()
        }
    }

    private func readAll() {
        perform {
            try await server.reader.readAll()
            if indexer.folder.isLinked, !indexer.folder.isMoved {
                Task { await indexer.readAll(summaries: false) }
            }
            Task { await server.sync(.reading) }
            await reload()
        }
    }
}
