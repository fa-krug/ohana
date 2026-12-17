import CoreSpotlight
import Foundation
import os
import SwiftUI
import UniformTypeIdentifiers

// The knowledge base's documents in Spotlight on iPhone and iPad: what the card says of each (its
// summary and keywords), so a scan is found by what it is about. Names come from the File Provider
// extension's files; on the Mac the system's search asks the server through the extension
// (`NSFileProviderSearching`), so this is iOS only. Emptied in the demo, after signing out and while
// the server has the knowledge base off. A result opens the document.

/// The identifiers of a document's Spotlight item: `knowledge/{familyId}/{documentId}`.
nonisolated enum KnowledgeSpotlightID {
    static func make(familyID: String, documentID: String) -> String { "knowledge/\(familyID)/\(documentID)" }

    static func parse(_ identifier: String) -> (familyID: String, documentID: String)? {
        let parts = identifier.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, parts[0] == "knowledge", !parts[1].isEmpty, !parts[2].isEmpty else { return nil }
        return (parts[1], parts[2])
    }

    /// A family's items are replaced together.
    static func domain(familyID: String) -> String { "knowledge/\(familyID)" }

    /// The app's link of an item: `ohana://f/{familyId}/knowledge/{documentId}`.
    static func url(for identifier: String) -> URL? {
        guard let (family, document) = parse(identifier),
            let familyPart = family.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
            let documentPart = document.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
        else { return nil }
        return URL(string: "ohana://f/\(familyPart)/knowledge/\(documentPart)")
    }
}

/// What Spotlight learns about one document.
nonisolated struct KnowledgeSpotlightEntry: Sendable, Equatable {
    let familyID: String
    let documentID: String
    let title: String
    let summary: String
    /// The card's keywords, the tags, whose it is and the family's name.
    let keywords: [String]
    let modified: Date?

    init(document: KnowledgeDocumentSummary, familyID: String, familyName: String) {
        self.familyID = familyID
        documentID = document.id
        title = (document.name as NSString).deletingPathExtension
        summary = document.summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var words: [String] = []
        for word in document.keywords + document.tags + [document.person?.name ?? "", familyName]
        where !word.isEmpty && !words.contains(word) {
            words.append(word)
        }
        keywords = words
        modified = document.mtime > 0 ? document.modified : nil
    }

    var item: CSSearchableItem {
        let set = CSSearchableItemAttributeSet(contentType: .content)
        set.title = title
        set.displayName = title
        set.contentDescription = summary.isEmpty ? keywords.joined(separator: ", ") : summary
        set.keywords = keywords
        set.contentModificationDate = modified
        let item = CSSearchableItem(
            uniqueIdentifier: KnowledgeSpotlightID.make(familyID: familyID, documentID: documentID),
            domainIdentifier: KnowledgeSpotlightID.domain(familyID: familyID), attributeSet: set)
        // Until the next sync replaces it.
        item.expirationDate = .distantFuture
        return item
    }
}

extension KnowledgeSpotlightEntry {
    /// What of a family's documents goes into the index: not those left out or without their file. (The
    /// server doesn't list files in the trash.)
    nonisolated static func entries(
        _ documents: some Sequence<KnowledgeDocumentSummary>, familyID: String,
        familyName: String
    ) -> [KnowledgeSpotlightEntry] {
        documents.filter { $0.status != .missing && $0.status != .excluded }
            .map { KnowledgeSpotlightEntry(document: $0, familyID: familyID, familyName: familyName) }
    }
}

/// When a family was last indexed, and how far its files were then.
nonisolated struct KnowledgeSpotlightMark: Equatable, Sendable {
    /// Cards are written by the server in its own time, which the files' anchor doesn't tell: again
    /// after this long, in seconds.
    static let interval: TimeInterval = 3600

    /// `FilesAPI.anchor`; nil from a server that keeps no files.
    var anchor: String?
    var date = Date()

    /// Something changed (a file left out, put in the trash, renamed), or it's been a while. An anchor
    /// that can't be had says nothing.
    static func isDue(_ mark: KnowledgeSpotlightMark?, anchor: String?, now: Date = Date()) -> Bool {
        guard let mark else { return true }
        if let anchor, anchor != mark.anchor { return true }
        return now.timeIntervalSince(mark.date) > interval
    }
}

#if os(iOS)
/// Keeps Spotlight in step with the knowledge base. One per app; each piece of work runs after the
/// one before it. Failures are logged, never shown.
final class KnowledgeSpotlight {
    static let shared = KnowledgeSpotlight()
    nonisolated static let log = Logger(subsystem: "de.fa-krug.Ohana", category: "spotlight")
    /// No family is indexed beyond this many documents (the newest).
    static let limit = 2000

    struct State: Hashable {
        /// Nil in the demo.
        var server: URL?
        var ready: Bool
        var knowledge: Bool
        var families: [String]
        var active: Bool

        init(_ app: AppModel, active: Bool) {
            server = app.isDemo ? nil : app.serverURL
            ready = app.phase == .ready && app.switching == nil
            knowledge = app.serverInfo?.hasKnowledge == true
            families = app.families.map(\.id)
            self.active = active
        }

        /// The account's part, without the window's.
        var account: State {
            var state = self
            state.active = true
            return state
        }
    }

    private var synced: State?
    private var marks: [String: KnowledgeSpotlightMark] = [:]
    private var revisions: [String: Int] = [:]
    /// Bumped by every sync of another account and emptying: older work that is still loading
    /// doesn't write.
    private var generation = 0
    private var queue: Task<Void, Never>?

    /// Every family of another account at once; of the same one, each time the app comes to the front,
    /// those whose files changed (`KnowledgeSpotlightMark`).
    func sync(_ app: AppModel, state: State) {
        guard CSSearchableIndex.isIndexingAvailable() else { return }
        let account = state.account
        guard account.server != nil, account.knowledge || app.serverInfo == nil else {
            guard synced != account else { return }
            synced = account
            marks = [:]
            enqueue { _ in await Self.write(nil, entries: []) }
            return
        }
        guard state.ready, state.active, account.knowledge, let client = app.client else { return }
        let isNew = synced != account
        synced = account
        if isNew { marks = [:] }
        let keepsFiles = FilesDomains.isAvailable(app.serverInfo)
        let families = app.families.map {
            (
                api: FamilyAPI(client: client, familyID: $0.id), name: $0.name,
                files: keepsFiles ? client.files(familyID: $0.id) : nil
            )
        }
        enqueue(supersedes: isNew) { [weak self] isCurrent in
            // A family the account left goes; one that doesn't answer keeps what the index has.
            if isNew { await Self.prune(keeping: families.map(\.api.familyID)) }
            for family in families {
                let id = family.api.familyID
                // Before the documents: what changes while they load is noticed the next time.
                let anchor = try? await family.files?.anchor()
                guard isCurrent(), KnowledgeSpotlightMark.isDue(self?.marks[id], anchor: anchor) else { continue }
                guard let entries = await Self.fetch(family.api, name: family.name), isCurrent() else { continue }
                await Self.write(id, entries: entries)
                self?.marks[id] = KnowledgeSpotlightMark(anchor: anchor)
            }
        }
    }

    /// A family's documents changed here: its items are replaced. The first revision seen is only the
    /// starting point (`sync` indexed it).
    func documentsChanged(in family: FamilyContext, revision: Int) {
        let id = family.family.id
        let previous = revisions[id]
        revisions[id] = revision
        guard let previous, previous != revision, family.knowledgeAvailable, CSSearchableIndex.isIndexingAvailable()
        else { return }
        let api = family.api, name = family.family.name
        enqueue(supersedes: false) { isCurrent in
            guard let entries = await Self.fetch(api, name: name), isCurrent() else { return }
            await Self.write(api.familyID, entries: entries)
        }
    }

    fileprivate func hasSeen(_ family: FamilyContext) -> Bool { revisions[family.family.id] != nil }

    private func enqueue(supersedes: Bool = true, _ work: @escaping (_ isCurrent: @escaping () -> Bool) async -> Void) {
        if supersedes { generation += 1 }
        let mine = generation
        let previous = queue
        queue = Task { [weak self] in
            await previous?.value
            await work { self?.generation == mine }
        }
    }

    /// The family's documents, page by page; nil when the server didn't answer.
    private static func fetch(_ api: FamilyAPI, name: String) async -> [KnowledgeSpotlightEntry]? {
        var documents: [KnowledgeDocumentSummary] = []
        do {
            var cursor: String?
            repeat {
                let page: KnowledgeDocumentsPage = try await api.get(
                    "/knowledge/documents",
                    query: KnowledgeDocumentQuery().items(cursor: cursor, limit: KnowledgeDocumentsPage.maxRefresh))
                documents += page.documents
                cursor = page.documents.isEmpty ? nil : page.nextCursor
            } while cursor != nil && documents.count < limit
        } catch {
            log.error("Can't load the documents for Spotlight: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        return KnowledgeSpotlightEntry.entries(documents.prefix(limit), familyID: api.familyID, familyName: name)
    }

    /// An index of its own: the recipes' is emptied as a whole. Its contents are the family's papers,
    /// so they're readable only once the device was unlocked.
    nonisolated private static func index() -> CSSearchableIndex {
        CSSearchableIndex(name: "knowledge", protectionClass: .completeUntilFirstUserAuthentication)
    }

    private static let familiesKey = "knowledgeSpotlightFamilies"

    /// Deletes the items of families indexed before that aren't among `families`.
    private static func prune(keeping families: [String]) async {
        let before = UserDefaults.standard.stringArray(forKey: familiesKey) ?? []
        UserDefaults.standard.set(families, forKey: familiesKey)
        for id in before where !families.contains(id) { await write(id, entries: []) }
    }

    /// Replaces a family's items (nil: everyone's) with `entries`, off the main actor.
    @concurrent
    private nonisolated static func write(_ family: String?, entries: [KnowledgeSpotlightEntry]) async {
        let index = index()
        do {
            if let family {
                try await index.deleteSearchableItems(withDomainIdentifiers: [
                    KnowledgeSpotlightID.domain(familyID: family)
                ])
            } else {
                try await index.deleteAllSearchableItems()
            }
            if !entries.isEmpty { try await index.indexSearchableItems(entries.map(\.item)) }
        } catch {
            log.error("Spotlight index failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}

// MARK: Triggers

/// The account's side (the app's root, every window).
struct KnowledgeSpotlightUpdates: ViewModifier {
    let app: AppModel
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        let state = KnowledgeSpotlight.State(app, active: scenePhase == .active)
        content.task(id: state) { KnowledgeSpotlight.shared.sync(app, state: state) }
    }
}

/// The family's side (inside the shell): its documents changing reindexes it, a moment later so a
/// burst of changes counts once.
struct KnowledgeSpotlightFamilyUpdates: ViewModifier {
    @Environment(FamilyContext.self) private var family

    func body(content: Content) -> some View {
        content.task(id: family.revision(.knowledge)) {
            let revision = family.revision(.knowledge)
            if KnowledgeSpotlight.shared.hasSeen(family) {
                try? await Task.sleep(for: .seconds(5))
                if Task.isCancelled { return }
            }
            KnowledgeSpotlight.shared.documentsChanged(in: family, revision: revision)
        }
    }
}
#endif
