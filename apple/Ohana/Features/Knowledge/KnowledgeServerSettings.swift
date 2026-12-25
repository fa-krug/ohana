import SwiftUI

/// Settings → Knowledge with the family's files on the server: the inbox on this device (editors; a
/// knowledge folder linked here before moves to the server by itself and then is the inbox), what is on
/// the server now, the family's consent to its AI provider (`KnowledgeConsentSection`), and the family's
/// tags (`KnowledgeTagsSettingsView`). Everything is read by itself.
struct KnowledgeServerSettings: View {
    @Environment(FamilyContext.self) private var family
    /// Nil for viewers.
    let server: KnowledgeServerFiles?
    let indexer: KnowledgeIndexer
    @State private var status: LoadState<KnowledgeStatusInfo> = .idle

    /// The counts change while files come in or are read and summarised.
    private var busy: Bool {
        if server?.working == true { return true }
        guard let info = status.value else { return false }
        return KnowledgeServerOverview.reading(info) > 0
    }

    var body: some View {
        Form {
            if let server { KnowledgeInboxSection(server: server, indexer: indexer) }
            KnowledgeServerOverview(status: status)
            KnowledgeConsentSection(consent: status.value?.aiConsent, reload: loadStatus)
            Section { KnowledgeTagsLink() }
        }
        .formStyle(.grouped)
        .readableWidth()
        .scrollContentBackground(.hidden)
        .refreshable { await loadStatus() }
        .task(id: family.revision(.knowledge)) { await loadStatus() }
        .task(id: busy) {
            while busy, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                if !Task.isCancelled { await loadStatus() }
            }
        }
        .onDisappear { server?.backup.seen() }
    }

    private func loadStatus() async {
        await LoadState.run($status, family.api.knowledgeStatus())
        guard let info = status.value, let server else { return }
        await server.backup.check(info.backup)
    }
}

/// What is on the server now: how many files, how much, what's new and what is still being read.
struct KnowledgeServerOverview: View {
    let status: LoadState<KnowledgeStatusInfo>

    /// Files no device has read yet and documents the server's worker hasn't finished.
    static func reading(_ info: KnowledgeStatusInfo) -> Int {
        (info.files?.unread ?? 0) + (info.working ?? 0)
    }

    var body: some View {
        Section("On the Server") {
            KnowledgeStatusRows(status: status) { info in
                if let files = info.files {
                    LabeledContent("Files") { Text(files.count, format: .number) }
                    LabeledContent("Size") { Text(files.bytes.formatted(.byteCount(style: .file))) }
                    if files.new > 0 { LabeledContent("New") { Text(files.new, format: .number) } }
                }
                let reading = Self.reading(info)
                if reading > 0 { LabeledContent("Being read") { Text(reading, format: .number) } }
            }
        }
    }
}
