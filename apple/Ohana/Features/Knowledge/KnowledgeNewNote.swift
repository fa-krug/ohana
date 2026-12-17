import SwiftUI

/// On a document an inbox brought: a name that says what it is and tags that suit it, from its text, to
/// accept with a tap. Worked out on the device (the rules, then Apple's on-device model where there is
/// one); nothing better than what the file has: only that it's new.
struct KnowledgeNewNote: View {
    let detail: KnowledgeDocumentDetail
    let server: KnowledgeServerFiles
    @Environment(FamilyContext.self) private var family
    @State private var name: String?
    @State private var tags: [String] = []
    @State private var saving = false

    private var document: KnowledgeDocumentSummary { detail.document }

    var body: some View {
        Group {
            if name != nil || !tags.isEmpty { suggestion }
        }
        .task(id: "\(document.hash) \(detail.textByPage.count)") { await suggest() }
    }

    private var suggestion: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("New from the inbox", systemImage: "tray.and.arrow.down")
                .font(.subheadline.weight(.semibold))
            if let name {
                offer("Use Name", Text(verbatim: name)) { FilesPatch(name: name) }
            }
            if !tags.isEmpty {
                offer("Add Tags", Text(verbatim: tags.joined(separator: ", "))) {
                    FilesPatch(tags: KnowledgeTags.cleaned(document.tags + tags))
                }
            }
        }
        .contentCard(tint: ModuleTint.knowledge)
    }

    private func offer(_ title: LocalizedStringKey, _ what: Text, patch: @escaping () -> FilesPatch) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            what
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(title) { accept(patch()) }
                .buttonStyle(.bordered)
                .disabled(saving)
        }
    }

    private func accept(_ patch: FilesPatch) {
        guard let node = document.nodeId else { return }
        saving = true
        perform {
            defer { saving = false }
            try await server.files.update(node, patch)
            if patch.name != nil { name = nil }
            if patch.tags != nil { tags = [] }
            family.didChange(.knowledge)
        }
    }

    private func suggest() async {
        let text = InboxSuggestion.text(detail.textByPage.map(\.text))
        guard !text.isEmpty else { return }
        let names = await server.inbox.names()
        let known = ScanFilingSettings().suggestable(await server.inbox.tags())
        take(LetterHeuristic.suggest(text, names: names, known: known), names: names, known: known)
        guard LetterModel.isAvailable, let better = await LetterModel.suggest(text, names: names, known: known),
              !Task.isCancelled else { return }
        take(better, names: names, known: known)
    }

    private func take(_ suggestion: LetterSuggestion, names: [String], known: [String]) {
        if let better = InboxSuggestion.fileName(suggestion, current: document.name, known: known, names: names) {
            name = better
        }
        let has = Set(document.tags.map { $0.lowercased() })
        let more = ScanTags.existing(suggestion.tags, known: known, names: names)
            .filter { !has.contains($0.lowercased()) }
        if !more.isEmpty { tags = more }
    }
}
