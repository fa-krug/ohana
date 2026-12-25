import SwiftUI

/// *History*: the contents a document's file on the server has and had in the last 30 days, each with
/// when it came, from whom, and its size. A tap opens it, its menu shares it; editors bring an earlier one
/// back (asked first: the one it has now becomes an earlier one, so that can be undone the same way).
struct KnowledgeHistoryView: View {
    let document: KnowledgeDocumentSummary
    @Environment(FamilyContext.self) private var family
    @State private var state: LoadState<FilesHistory> = .idle
    @State private var opener = KnowledgeOriginalOpener()
    @State private var restoring: FilesVersion?

    var body: some View {
        LoadStateView(state: state, retry: load, keepsContent: true) { list($0) }
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            .ohanaBackground(ModuleTint.knowledge)
            .navigationTitle("History")
            .navigationSubtitleCompat(document.name)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .task(id: family.revision(.knowledge)) { await load() }
            .knowledgeOriginal(opener)
            .alert("Restore this version?",
                   isPresented: Binding(get: { restoring != nil }, set: { if !$0 { restoring = nil } }),
                   presenting: restoring) { version in
                Button("Restore") { restore(version) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("The current version becomes an earlier one and can be brought back.")
            }
    }

    private func list(_ history: FilesHistory) -> some View {
        List {
            Section("Current Version") {
                // An older server doesn't tell it: as the document has it then.
                row(history.current ?? FilesVersion(hash: document.hash, size: document.size, mtime: document.mtime))
            }
            Section {
                ForEach(history.versions) { row($0, isEarlier: true) }
                if history.versions.isEmpty {
                    Text("Once the file is changed, its earlier versions appear here.")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Earlier Versions")
            } footer: {
                Text("Earlier versions are kept for 30 days.")
            }
        }
        .readableWidth()
        .refreshable { await load() }
    }

    private func row(_ version: FilesVersion, isEarlier: Bool = false) -> some View {
        HStack(spacing: 12) {
            Button { open(version, isEarlier: isEarlier) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: KnowledgeHistoryText.when(version.date))
                    Text(verbatim: KnowledgeHistoryText.details(version))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text("Opens this version"))
            KnowledgeRowMenu { actions(version, isEarlier: isEarlier) }
        }
        .contextMenu { actions(version, isEarlier: isEarlier) }
        .swipeActions {
            if isEarlier { restoreButton(version).tint(ModuleTint.knowledge) }
        }
    }

    @ViewBuilder
    private func actions(_ version: FilesVersion, isEarlier: Bool) -> some View {
        Button("Share", systemImage: "square.and.arrow.up") {
            guard let source = source(version, isEarlier: isEarlier) else { return }
            opener.share(source, name: name(version, isEarlier: isEarlier))
        }
        if isEarlier { restoreButton(version) }
    }

    @ViewBuilder
    private func restoreButton(_ version: FilesVersion) -> some View {
        if family.knowledgeEditable {
            Button("Restore", systemImage: "arrow.uturn.backward") { restoring = version }
        }
    }

    // MARK: Opening and restoring

    private func source(_ version: FilesVersion, isEarlier: Bool) -> KnowledgeOriginalSource? {
        guard let files = family.files, let node = document.nodeId else { return nil }
        return isEarlier ? .version(files, id: node, hash: version.hash) : .server(files, id: node, hash: version.hash)
    }

    private func name(_ version: FilesVersion, isEarlier: Bool) -> String {
        isEarlier ? KnowledgeShareNames.earlier(document.name, from: version.date) : document.name
    }

    private func open(_ version: FilesVersion, isEarlier: Bool) {
        guard let source = source(version, isEarlier: isEarlier) else { return }
        let when = KnowledgeHistoryText.when(version.date)
        let heading = KnowledgeOriginalOpener.Heading(title: document.name,
                                                      note: String(localized: "Earlier version · \(when)"))
        opener.open(source, name: name(version, isEarlier: isEarlier), heading: isEarlier ? heading : nil)
    }

    private func load() async {
        guard let files = family.files, let node = document.nodeId else { return }
        await LoadState.run($state.animatingReloads()) { try await files.history(of: node) }
    }

    private func restore(_ version: FilesVersion) {
        perform {
            guard let files = family.files, let node = document.nodeId else { return }
            try await files.restoreVersion(version.hash, of: node)
            family.didChange(.knowledge)
            // Its text is another: this device reads it, if it can.
            if let server = family.knowledgeFiles { Task { await server.sync(.reading) } }
        }
    }
}

nonisolated enum KnowledgeHistoryText {
    /// "Today at 14:10", "12 Dec 2026 at 9:00".
    static func when(_ date: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        let text = formatter.string(from: date)
        return text.prefix(1).uppercased(with: locale) + text.dropFirst()
    }

    /// "Anna · 1.2 MB"; only the size when nobody knows who.
    static func details(_ version: FilesVersion, locale: Locale = .current) -> String {
        let size = version.size.formatted(.byteCount(style: .file).locale(locale))
        return [version.author?.name, size].compactMap(\.self).joined(separator: " · ")
    }
}

/// What can be done with a row, behind "…" at its end.
struct KnowledgeRowMenu<Items: View>: View {
    @ViewBuilder let items: Items

    var body: some View {
        Menu {
            items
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
