import SwiftUI

/// An editor's sheet for a document: its file's name, whose it is (one or more of the family's members,
/// accounts and people without one, in the order they were picked) and its file's tags. A document
/// without a file on the server (one of a linked folder: its name and Finder tags are the device's) only
/// gets its people. Save sends only what changed (`KnowledgeDocumentChanges`): the file's name and tags
/// (`FilesAPI.update`), then the people (`PATCH …/knowledge/documents/{id}`).
struct KnowledgeDocumentEditor: View {
    let document: KnowledgeDocumentSummary
    @Environment(FamilyContext.self) private var family
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var people: [String]
    @State private var tags: [String]
    /// What is still in the tag field (it counts as added).
    @State private var newTag = ""
    @State private var members: [KnowledgeMember] = []
    @State private var membersLoaded = false
    @State private var known: [String] = []
    @State private var saving = false

    init(document: KnowledgeDocumentSummary) {
        self.document = document
        _name = State(initialValue: document.name)
        _people = State(initialValue: document.people.map(\.id))
        _tags = State(initialValue: document.tags)
    }

    /// Name and tags are the file's on the server.
    private var editsFile: Bool { document.nodeId != nil && family.files != nil }

    private var changes: KnowledgeDocumentChanges {
        KnowledgeDocumentChanges(document, name: name, people: people, tags: tags + [newTag], file: editsFile)
    }

    /// Why the name can't be taken; nil for one it takes.
    private var nameProblem: FilesNameProblem? {
        guard editsFile else { return nil }
        return FilesNameProblem(KnowledgeFileName.kept(name, extensionOf: document.name))
    }

    private var canSave: Bool {
        !saving && nameProblem == nil && (!editsFile || !name.trimmingCharacters(in: .whitespaces).isEmpty)
    }

    /// The family's members, and whoever the document names that isn't among them any more.
    private var choices: [KnowledgeMember] {
        let ids = Set(members.map(\.id))
        return members + document.people.filter { !ids.contains($0.id) }
            .map { KnowledgeMember(id: $0.id, name: $0.name, color: nil, photo: nil) }
    }

    private var otherTags: [String] {
        let current = Set(tags.map { $0.lowercased() })
        return known.filter { !current.contains($0.lowercased()) }
    }

    var body: some View {
        NavigationStack {
            Form {
                if editsFile { nameSection }
                peopleSection
                if editsFile { tagSections }
            }
            .formStyle(.grouped)
            .navigationTitle("Edit Document")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { CancelButton(hasChanges: !changes.isEmpty) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(!canSave)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .discardGuard(hasChanges: !changes.isEmpty)
        .errorBanner()
        .task {
            async let found = KnowledgeMember.load(family.api)
            if editsFile { known = await ScanKnowledge.serverTags(family.api.knowledgeTags()) }
            if let found = await found { members = found }
            membersLoaded = true
        }
        #if os(macOS)
        .frame(minWidth: 400, idealWidth: 460, minHeight: 440, idealHeight: 560)
        #endif
    }

    // MARK: Sections

    private var nameSection: some View {
        Section {
            TextField("Name", text: $name)
                .autocorrectionDisabled()
        } footer: {
            if let nameProblem, let reason = nameProblem.errorDescription {
                Text(verbatim: reason).foregroundStyle(.red)
            }
        }
    }

    private var peopleSection: some View {
        Section("People") {
            if !membersLoaded, choices.isEmpty {
                ProgressView().frame(maxWidth: .infinity)
            }
            ForEach(choices) { member in
                let picked = people.contains(member.id)
                Button { people = KnowledgePeoplePick.toggled(member.id, in: people) } label: {
                    HStack(spacing: 10) {
                        MemberIcon(name: member.name, color: member.color, photo: member.photo, size: 24)
                        Text(verbatim: member.name).foregroundStyle(.primary)
                        Spacer()
                        if picked {
                            Image(systemName: "checkmark")
                                .accessibilityHidden(true)
                                .fontWeight(.semibold)
                                .foregroundStyle(ModuleTint.knowledge)
                        }
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(!picked && people.count >= KnowledgePeoplePick.max)
                .accessibilityAddTraits(picked ? .isSelected : [])
            }
        }
    }

    @ViewBuilder
    private var tagSections: some View {
        Section("Tags") {
            if !tags.isEmpty {
                chips(tags, systemImage: "xmark") { tag in tags.removeAll { $0 == tag } }
            }
            TextField("Add Tag", text: $newTag)
                .autocorrectionDisabled()
                .onSubmit {
                    tags = KnowledgeTags.cleaned(tags + [newTag])
                    newTag = ""
                }
        }
        if !otherTags.isEmpty {
            Section("The Family’s Tags") {
                chips(otherTags, systemImage: "plus") { tags.append($0) }
            }
        }
    }

    private func chips(_ tags: [String], systemImage: String, action: @escaping (String) -> Void) -> some View {
        RecipeFlowLayout(spacing: 6) {
            ForEach(tags, id: \.self) { tag in
                Button { action(tag) } label: {
                    HStack(spacing: 4) {
                        Text(verbatim: tag).lineLimit(1)
                        Image(systemName: systemImage)
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    .font(.callout)
                    .chip()
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: Saving

    /// The file first (a name the folder already has is refused there), then the people; what went
    /// through shows even when the rest fails.
    private func save() {
        let changes = changes
        guard !changes.isEmpty else { return dismiss() }
        saving = true
        perform {
            defer { saving = false }
            var sent = false
            defer { if sent { family.didChange(.knowledge) } }
            if let patch = changes.file, let node = document.nodeId, let files = family.files {
                if let name = patch.name, let problem = FilesNameProblem(name) { throw problem }
                try await files.update(node, patch)
                sent = true
            }
            if let people = changes.people {
                try await family.api.setKnowledgeDocumentPeople(document.id, people)
                sent = true
            }
            dismiss()
        }
    }
}

/// What the document editor changed, as what to send: nil (or empty) for what stays.
nonisolated struct KnowledgeDocumentChanges: Equatable, Sendable {
    /// Whose it is, members' ids in the order they were picked.
    var people: [String]?
    /// The file's new name and tags, only what changed.
    var file: FilesPatch?

    var isEmpty: Bool { people == nil && file == nil }

    init(people: [String]? = nil, file: FilesPatch? = nil) {
        self.people = people
        self.file = file
    }

    /// `name` as typed (a blank one is no change; the extension kept when left out), `tags` with what is
    /// still in the field; `file` false (no file on the server): only the people.
    init(_ document: KnowledgeDocumentSummary, name: String, people: [String], tags: [String], file: Bool) {
        if people != document.people.map(\.id) { self.people = people }
        guard file else { return }
        var patch = FilesPatch()
        let kept = KnowledgeFileName.kept(name, extensionOf: document.name)
        if !kept.isEmpty, kept != document.name { patch.name = kept }
        let cleaned = KnowledgeTags.cleaned(tags)
        if cleaned != KnowledgeTags.cleaned(document.tags) { patch.tags = cleaned }
        if !patch.isEmpty { self.file = patch }
    }
}

/// Picking whose a document is.
nonisolated enum KnowledgePeoplePick {
    /// The most the server takes.
    static let max = 20

    /// `id` taken out, or added after the others.
    static func toggled(_ id: String, in people: [String]) -> [String] {
        people.contains(id) ? people.filter { $0 != id } : people + [id]
    }
}
