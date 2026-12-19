import SwiftUI

/// What an editor does to a document (edit its name, people and tags; trash its file on the server) and
/// where it shows on this device: the menu's items (`KnowledgeFileMenu`) set what is asked for, the page
/// shows the alerts and sheets (`.knowledgeFileActions`).
@Observable
final class KnowledgeFileActions {
    struct Target: Identifiable {
        let node: String
        let name: String

        var id: String { node }

        init?(_ document: KnowledgeDocumentSummary) {
            guard let node = document.nodeId else { return nil }
            self.node = node
            name = document.name
        }
    }

    /// The document in `KnowledgeDocumentEditor`.
    var editing: KnowledgeDocumentSummary?
    var trashing: Target?
    /// Its versions are shown.
    var showsHistory = false
    /// It's in the trash: the page closes and asks the server nothing more.
    private(set) var trashed = false

    func movedToTrash() {
        trashed = true
    }
}

/// The file's part of a document's More menu: *History* and *Show in Finder* / *Show in Files* for
/// everyone where the file is on the server, *Edit* for editors (a document of a linked folder: its
/// people only), *Move to Trash* for editors where the file is on the server.
struct KnowledgeFileMenu: View {
    let document: KnowledgeDocumentSummary
    let actions: KnowledgeFileActions
    /// The copy on the device shows: nothing is changed.
    var disabled = false
    @Environment(FamilyContext.self) private var family
    @State private var domains = FilesDomains.shared

    var body: some View {
        if family.files != nil, let target = KnowledgeFileActions.Target(document) {
            Button("History", systemImage: "clock.arrow.circlepath") { actions.showsHistory = true }
            if domains.shows(familyID: family.api.familyID) { FilesShowButton(itemID: target.node) }
            if family.knowledgeEditable {
                Section {
                    KnowledgeEditButton(document: document, actions: actions).disabled(disabled)
                    Button("Move to Trash", systemImage: "trash", role: .destructive) { actions.trashing = target }
                }
            }
        } else if family.knowledgeEditable {
            KnowledgeEditButton(document: document, actions: actions).disabled(disabled)
        }
    }
}

/// *Edit*: the document's name, people and tags (`KnowledgeDocumentEditor`).
struct KnowledgeEditButton: View {
    let document: KnowledgeDocumentSummary
    let actions: KnowledgeFileActions

    var body: some View {
        Button("Edit", systemImage: "pencil") { actions.editing = document }
    }
}

/// Shows a file of the family (none: its place) in Finder or the Files app.
struct FilesShowButton: View {
    var itemID: String?
    @Environment(FamilyContext.self) private var family

    var body: some View {
        Button(action: show) {
            #if os(macOS)
            Label("Show in Finder", systemImage: "folder")
            #else
            Label("Show in Files", systemImage: "folder")
            #endif
        }
    }

    private func show() {
        perform { try await FilesDomains.shared.show(familyID: family.api.familyID, itemID: itemID) }
    }
}

extension View {
    /// The alerts and sheets of `actions`; moved to the trash, the page closes.
    func knowledgeFileActions(_ actions: KnowledgeFileActions) -> some View {
        modifier(KnowledgeFileActionsPresentation(actions: actions))
    }
}

private struct KnowledgeFileActionsPresentation: ViewModifier {
    @Bindable var actions: KnowledgeFileActions
    @Environment(FamilyContext.self) private var family
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        content
            .alert("Move “\(actions.trashing?.name ?? "")” to the trash?", isPresented: shown(\.trashing),
                   presenting: actions.trashing) { target in
                Button("Move to Trash", role: .destructive) { trash(target) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("It can be restored for 30 days.")
            }
            .sheet(item: $actions.editing) { KnowledgeDocumentEditor(document: $0) }
    }

    private func shown(_ path: ReferenceWritableKeyPath<KnowledgeFileActions, KnowledgeFileActions.Target?>)
        -> Binding<Bool> {
        Binding(get: { actions[keyPath: path] != nil }, set: { if !$0 { actions[keyPath: path] = nil } })
    }

    private func trash(_ target: KnowledgeFileActions.Target) {
        perform {
            guard let files = family.files else { return }
            try await files.trash(target.node)
            actions.movedToTrash()
            dismiss()
            family.didChange(.knowledge)
        }
    }
}

nonisolated enum KnowledgeFileName {
    /// What the user typed as a file name: trimmed, with the file's extension when it was left out (a
    /// PDF without ".pdf" doesn't open).
    static func kept(_ typed: String, extensionOf old: String) -> String {
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        let ext = (old as NSString).pathExtension
        guard !name.isEmpty, !ext.isEmpty, (name as NSString).pathExtension.isEmpty else { return name }
        return "\(name).\(ext)"
    }
}
