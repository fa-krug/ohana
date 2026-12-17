import SwiftUI

/// Settings → Knowledge: the family's knowledge folder on this device (choose, change, remove;
/// a marker of another family or a folder other than the family's asks first) and its index: what's
/// in it (GET /knowledge/status with the indexer's own state: one progress bar over what the device
/// still sends and what the server still works on, files this device can't read), the family's one switch
/// *Read with the assistant* (`aiScans`, shown where its AI can read, `readsScans`; off: read on the
/// device only; on: summaries and keywords written, every page of PDFs and images sent), *Read Now* (what's
/// new or changed) and *Read All* (confirmed; `KnowledgeIndexer.readAll`: every file read again,
/// each summary written anew as its file comes in, with the switch on; resumed after a lost
/// connection), side by side.
/// Only where `FamilyContext.knowledgeAvailable` (module on, not the demo). A viewer gets only the
/// folder, to open the originals here: just the family's own folder links (its marker), nothing is
/// read in or sent (`knowledgeEditable`). All this with a server that doesn't keep files; with one that
/// does: `KnowledgeServerSettings`.
struct KnowledgeSettingsView: View {
    @Environment(FamilyContext.self) private var family

    var body: some View {
        Group {
            if family.knowledgeAvailable {
                if family.files != nil {
                    KnowledgeServerSettings(server: family.knowledgeFiles, indexer: family.knowledge)
                } else {
                    KnowledgeSettingsForm(indexer: family.knowledge)
                }
            } else {
                ContentUnavailableView("Not available", systemImage: "books.vertical")
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .ohanaBackground(ModuleTint.knowledge)
        .navigationTitle("Knowledge")
    }
}

/// A chosen folder that asks first (`KnowledgeFolderError`), and the folder to use anyway.
private struct KnowledgeLinkConflict {
    let url: URL
    let error: KnowledgeFolderError
}

private struct KnowledgeSettingsForm: View {
    @Environment(FamilyContext.self) private var family
    let indexer: KnowledgeIndexer

    @State private var folder: KnowledgeFolder.State = .none
    @State private var status: LoadState<KnowledgeStatusInfo> = .idle
    @State private var choosing = false
    @State private var linking = false
    @State private var conflict: KnowledgeLinkConflict?
    @State private var removing = false
    /// The setting as just chosen, until the server's status says it.
    @State private var aiScans: Bool?
    @State private var savingAIScans = false
    @State private var askingReadAll = false

    private var running: Bool {
        switch indexer.phase {
        case .scanning, .hashing, .uploading: true
        case .idle, .failed: false
        }
    }

    var body: some View {
        Form {
            folderSection
            if family.knowledgeEditable, folder != .none || status.value?.folder != nil {
                indexSection
            }
        }
        .formStyle(.grouped)
        .readableWidth()
        .scrollContentBackground(.hidden)
        .refreshable { await loadStatus() }
        .task { await loadStatus() }
        .onAppear { folder = indexer.folder.state() }
        .onChange(of: indexer.phase) { _, phase in
            // A run (or the uploads after it) finished: the server's counts changed.
            switch phase {
            case .idle, .failed:
                folder = indexer.folder.state()
                Task { await loadStatus() }
            case .scanning, .hashing, .uploading:
                break
            }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
            switch result {
            case let .success(url): link(url)
            case let .failure(error): ErrorBanner.shared.show(error)
            }
        }
        .alert(Text(verbatim: conflict?.error.localizedDescription ?? ""),
               isPresented: Binding(get: { conflict != nil }, set: { if !$0 { conflict = nil } }),
               presenting: conflict) { conflict in
            Button("Use This Folder") { link(conflict.url, accepted: conflict.error) }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Stop reading this folder on this device?", isPresented: $removing) {
            Button("Remove from This Device", role: .destructive, action: unlink)
            Button("Cancel", role: .cancel) {}
        }
        .alert("Index everything again?", isPresented: $askingReadAll) {
            Button("Read All", action: readAll)
            Button("Cancel", role: .cancel) {}
        } message: {
            if writesCards {
                Text("Every file is read again from scratch and every summary written anew: one request to the family’s AI provider each. The summaries stay until their new ones are written.")
            } else {
                Text("Every file is read again from scratch.")
            }
        }
        .task(id: indexer.work.isActive || running) {
            // While documents are read, sent and summarised, the count of what's left goes down.
            guard indexer.work.isActive || running else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                if Task.isCancelled { return }
                await loadStatus()
            }
        }
    }

    // MARK: The folder

    private var folderSection: some View {
        Section {
            switch folder {
            case .none:
                Label("No folder chosen on this device", systemImage: "folder")
                    .foregroundStyle(.secondary)
                chooseButton("Choose Folder")
            case .missing:
                Label("The folder can’t be found any more.", systemImage: "folder.badge.questionmark")
                    .foregroundStyle(.orange)
                chooseButton("Choose Again")
                removeButton
            case .replaced:
                Label("Another device now reads a different folder.", systemImage: "folder.badge.minus")
                    .foregroundStyle(.orange)
                chooseButton("Choose Folder")
                removeButton
            case let .linked(url, _):
                KnowledgeFolderLabel(url: url)
                chooseButton("Change")
                removeButton
            }
        } header: {
            Text("Folder")
        } footer: {
            if family.knowledgeEditable {
                Text("Only the files’ text goes to the family’s server, never the files.")
            } else {
                Text("The folder an editor chose for the family, so this device opens the originals.")
            }
        }
    }

    private func chooseButton(_ title: LocalizedStringKey) -> some View {
        Button {
            choosing = true
        } label: {
            if linking {
                ProgressView()
            } else {
                Text(title)
            }
        }
        .disabled(linking)
    }

    private var removeButton: some View {
        Button("Remove from This Device", role: .destructive) { removing = true }
            .disabled(linking)
    }

    /// Makes `url` the family's folder on this device (what the device kept of another goes),
    /// then reads it.
    private func link(_ url: URL, accepted: KnowledgeFolderError? = nil) {
        linking = true
        Task {
            defer { linking = false }
            do {
                try await indexer.link(url, accepted: accepted, canChange: family.knowledgeEditable)
                folder = indexer.folder.state()
                family.indexKnowledge(force: true)
                await loadStatus()
            } catch let error as KnowledgeFolderError where error.asksFirst {
                conflict = KnowledgeLinkConflict(url: url, error: error)
            } catch {
                ErrorBanner.shared.show(error)
            }
        }
    }

    private func unlink() {
        Task {
            await indexer.unlink()
            folder = indexer.folder.state()
        }
    }

    // MARK: The index

    /// The family's switch is shown: its AI can read (`readsScans`) and there's a folder.
    private var offersAssistant: Bool {
        guard let info = status.value else { return false }
        return info.folder != nil && info.readsScans
    }

    @ViewBuilder
    private var indexSection: some View {
        Section {
            progress
            if case let .failed(message) = indexer.phase {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            if indexer.readingAll != nil, case .failed = indexer.phase {
                Text("Read All goes on by itself, once the connection is back too.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if !running, let run = indexer.lastRun {
                if run.files == 0 {
                    Label("The folder looks empty.", systemImage: "tray")
                        .foregroundStyle(.secondary)
                }
                if run.unhashable > 0 {
                    Label("\(run.unhashable) files couldn’t be loaded from iCloud.", systemImage: "icloud.slash")
                        .foregroundStyle(.orange)
                }
                if run.deferred > 0 {
                    Label("\(run.deferred) files wait to be loaded from iCloud.", systemImage: "icloud.and.arrow.down")
                        .foregroundStyle(.secondary)
                }
            }
            KnowledgeStatusRows(status: status) { counts($0) }
            if !indexer.unreadable.isEmpty {
                DisclosureGroup {
                    ForEach(indexer.unreadable.keys.sorted(), id: \.self) { path in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: path)
                                .font(.footnote)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if let reason = indexer.unreadable[path]?.reason {
                                Text(verbatim: reason)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } label: {
                    Text("Files this device can’t read: \(indexer.unreadable.count)")
                }
            }
            if offersAssistant, let info = status.value {
                Toggle("Read with the assistant", isOn: Binding {
                    aiScans ?? (info.aiScans == true)
                } set: { on in
                    setAIScans(on)
                })
                .disabled(savingAIScans)
            }
            if folder.url != nil {
                // Side by side and as wide as each other; stacked when large text doesn't fit them on
                // one line each (they wrapped into uneven pills).
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { readButtons }
                    VStack(spacing: 12) { readButtons }
                }
                // Each its own button in the row (a plain row would press both).
                .buttonStyle(.bordered)
                .disabled(running)
            }
        } header: {
            Text("Index")
        } footer: {
            if offersAssistant {
                Text("With “Read with the assistant” off, the documents are read on this device only. With it on, the family’s AI provider gets each document’s text to write a summary and search words, and every page of PDFs and pictures as an image. Read Now reads what’s new or changed, Read All reads everything again.")
            } else {
                Text("Read Now reads what’s new or changed, Read All everything again.")
            }
        }
    }

    @ViewBuilder private var readButtons: some View {
        Button { family.indexKnowledge(force: true) } label: {
            Label("Read Now", systemImage: "arrow.clockwise")
                .lineLimit(1)
                .frame(maxWidth: .infinity)
        }
        Button { askingReadAll = true } label: {
            Label("Read All", systemImage: "arrow.triangle.2.circlepath")
                .lineLimit(1)
                .frame(maxWidth: .infinity)
        }
    }

    // MARK: The assistant

    private func setAIScans(_ on: Bool) {
        aiScans = on
        savingAIScans = true
        Task {
            defer { savingAIScans = false }
            do {
                try await family.api.setKnowledgeAIScans(on)
                indexer.scanSettingChanged()
                // Every scan in the folder is checked once now, not at the next read.
                if on { family.indexKnowledge(force: true) }
                await loadStatus()
            } catch {
                ErrorBanner.shared.show(error)
            }
            aiScans = nil
        }
    }

    // MARK: Reading everything

    /// The server writes summaries (the family's AI set up, the assistant on, the switch on).
    private var writesCards: Bool { status.value?.cards == true }

    /// *Read All*: every file read again on this device, each summary written anew as its file
    /// comes in (the indexer keeps at it until done, after a lost connection too). A server from
    /// before `working` writes them anew only when asked for all of them at the end.
    private func readAll() {
        let askForSummaries = writesCards && status.value?.working == nil
        Task {
            await indexer.readAll(summaries: askForSummaries)
            family.didChange(.knowledge)
            await loadStatus()
        }
    }

    /// The one progress row: the folder looked through and its files checked, then everything
    /// still to do with the documents (`KnowledgeWorkProgress`).
    @ViewBuilder
    private var progress: some View {
        switch indexer.phase {
        case .scanning:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Looking through the folder…")
            }
        case let .hashing(done, total):
            ProgressView(value: Double(done), total: Double(max(total, 1))) {
                Text("Checking files")
            } currentValueLabel: {
                Text("\(done) of \(total)")
            }
        case .uploading, .idle, .failed:
            let work = indexer.work
            if work.isActive {
                ProgressView(value: Double(work.done), total: Double(work.total)) {
                    if indexer.readingAll != nil {
                        Text("Reading every file again")
                    } else {
                        Text("Reading documents")
                    }
                } currentValueLabel: {
                    Text("\(work.done) of \(work.total)")
                }
            } else if indexer.readingAll != nil || running {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    if indexer.readingAll != nil {
                        Text("Reading every file again")
                    } else {
                        Text("Reading documents")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func counts(_ info: KnowledgeStatusInfo) -> some View {
        KnowledgeCountRows(counts: info.counts)
        if let read = info.folder?.lastManifestAt.flatMap(Date.server) {
            LabeledContent("Last read") {
                Text(verbatim: lastRead(read, device: info.folder?.lastManifestDevice))
            }
        }
    }

    /// "2 hours ago · Anna’s iPhone"; this device by that name.
    private func lastRead(_ date: Date, device: String?) -> String {
        let when = date.formatted(.relative(presentation: .named))
        guard let device, !device.isEmpty else { return when }
        let name = KnowledgeDevice.isThisDevice(device, own: indexer.deviceName) ? String(localized: "This device") : device
        return "\(when) · \(name)"
    }

    private func loadStatus() async {
        await LoadState.run($status, family.api.knowledgeStatus())
        guard let info = status.value else { return }
        // What's left: the device's uploads now and the server's documents in the worker (an
        // older server: those waiting to be read and the cards waiting).
        let cardsWaiting = writesCards ? info.cardCounts?.pending ?? 0 : 0
        let server = info.working ?? info.counts.pending + cardsWaiting
        indexer.work.update(remaining: indexer.waiting + server, atLeast: indexer.readingAll?.total ?? 0)
    }
}

/// The server's status in a section: a spinner until it's there, why it isn't, or `content`'s rows.
struct KnowledgeStatusRows<Content: View>: View {
    let status: LoadState<KnowledgeStatusInfo>
    @ViewBuilder let content: (KnowledgeStatusInfo) -> Content

    var body: some View {
        switch status {
        case .idle, .loading:
            ProgressView().frame(maxWidth: .infinity)
        case let .failed(message):
            Label(message, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        case let .loaded(info), let .saved(info, _, _):
            content(info)
        }
    }
}

/// How many documents there are; those not read yet, failed and missing only when there are some.
struct KnowledgeCountRows: View {
    let counts: KnowledgeStatusInfo.Counts
    /// Files on the server no device has read yet.
    var unread = 0

    var body: some View {
        LabeledContent("Documents") { Text(counts.ready, format: .number) }
        if unread > 0 { LabeledContent("Not read yet") { Text(unread, format: .number) } }
        if counts.failed > 0 { LabeledContent("Failed") { Text(counts.failed, format: .number) } }
        if counts.missing > 0 { LabeledContent("Missing") { Text(counts.missing, format: .number) } }
    }
}

/// Settings → Knowledge's row: the folder on this device, or that there's none.
struct KnowledgeFolderStatus: View {
    @Environment(FamilyContext.self) private var family
    @State private var state: KnowledgeFolder.State = .none

    var body: some View {
        Group {
            switch state {
            case let .linked(url, _): Text(verbatim: FileManager.default.displayName(atPath: url.path))
            case .missing: Text("Not found")
            case .replaced: Text("Replaced")
            case .none: Text("Off")
            }
        }
        .lineLimit(1)
        .task(id: family.knowledge.phase) { state = family.knowledge.folder.state() }
    }
}

private extension KnowledgeFolderError {
    /// Choosing the folder anyway is up to the user (`link(_:api:override:)`).
    var asksFirst: Bool {
        switch self {
        case .otherFamily, .otherFolder, .serverHasFolder: true
        case .unreadable, .missing, .notInFolder, .notFamilysFolder: false
        }
    }
}

/// Where a folder is, for people.
enum KnowledgeFolderPlace {
    /// "iCloud Drive › Family" for a folder in iCloud Drive (its own name left out), "On My iPhone ›
    /// Family" for one on an iPhone or iPad, else the name of the folder it's in; nil for iCloud Drive
    /// itself and the top of a disk.
    static func describe(_ folder: URL) -> String? {
        let parts = folder.standardizedFileURL.pathComponents
        if let top = deviceStorage(parts) {
            guard top < parts.count - 1 else { return nil }
            return ([onMyDevice] + parts[(top + 1)..<(parts.count - 1)]).joined(separator: " › ")
        }
        if let drive = parts.lastIndex(of: "com~apple~CloudDocs"), drive > 0, parts[drive - 1] == "Mobile Documents" {
            guard drive < parts.count - 1 else { return nil }
            return (["iCloud Drive"] + parts[(drive + 1)..<(parts.count - 1)]).joined(separator: " › ")
        }
        let parent = folder.standardizedFileURL.deletingLastPathComponent()
        guard parent.path != "/", parent.path != folder.standardizedFileURL.path else { return nil }
        return FileManager.default.displayName(atPath: parent.path)
    }

    /// Where *On My iPhone* (or an app's folder in it) begins in a path on iOS; its folders' own names
    /// say nothing to people.
    static func deviceStorage(_ parts: [String]) -> Int? {
        guard let containers = parts.firstIndex(of: "Containers") else { return nil }
        return parts.indices.dropFirst(containers).first { index in
            parts[index] == "File Provider Storage"
                || parts[index] == "Documents" && UUID(uuidString: parts[index - 1]) != nil
        }
    }

    private static var onMyDevice: String {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .pad { return String(localized: "On My iPad") }
        #endif
        return String(localized: "On My iPhone")
    }
}
