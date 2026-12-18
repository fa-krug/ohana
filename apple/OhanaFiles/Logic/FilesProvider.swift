import FileProvider
import Foundation
import Synchronization
import UniformTypeIdentifiers

/// What the extension does with the family's files, apart from being an extension: every call of
/// `FilesExtension` ends here, and the tests call it with a stubbed server. One per call (the
/// connection may have changed); `roots` is what outlives it.
///
/// Two rules run through it. Nothing is lost: when both sides changed a file, the server's stays
/// and the device's becomes a second file; what can't be stored stays on the device with an error.
/// And everything can be repeated: the system replays a call after a crash, so each step first
/// looks whether it's done already.
nonisolated struct FilesProvider: Sendable {
    /// The root folder's id, asked for once.
    final class Roots: Sendable {
        private let id = Mutex<String?>(nil)
        var value: String? {
            get { id.withLock { $0 } }
            set { id.withLock { $0 = newValue } }
        }
    }

    struct Outcome: Sendable {
        /// Nil: the system removes its item.
        var item: FilesProviderItem?
        /// What isn't the server's to keep: it stays on the device.
        var pending: NSFileProviderItemFields = []
        /// The server has other contents than the device: the system loads them.
        var fetch = false
    }

    /// What the system says happened to an item on the device (`modify`).
    struct Edit: Sendable {
        var template: FilesTemplate
        /// The item as the device had it before.
        var base: FilesBase
        var fields: NSFileProviderItemFields
        var contents: URL?
        var options: NSFileProviderModifyItemOptions = []

        var intoTrash: Bool { template.parent == .trashContainer }
    }

    let api: FilesAPI
    /// The place's name in Finder and Files.
    var name = "Ohana"
    /// What the device is called, for conflicting copies.
    var device = ""
    var roots = Roots()
    /// Emptied out of this device's Trash.
    var dismissed = FilesDismissed()
    /// A directory on the same volume as the files the system shows.
    var temporaryDirectory: @Sendable () throws -> URL = { FileManager.default.temporaryDirectory }
    /// Something changed besides the item of the call: the system should ask for changes.
    var changed: @Sendable () -> Void = {}

    /// Kept on the device only: the date last used, favorites (both a person's own, not the
    /// family's), extended attributes, the old type codes.
    static let localFields: NSFileProviderItemFields = [
        .lastUsedDate, .favoriteRank, .extendedAttributes, .typeAndCreator
    ]
    /// On a change also the flags ("hide extension") and the creation date, which the server has no
    /// place for. On creation the system takes the item's as answered.
    static let localChanges = localFields.union([.fileSystemFlags, .creationDate])

    // MARK: Items

    func item(for identifier: NSFileProviderItemIdentifier) async throws -> FilesProviderItem {
        switch identifier {
        case .trashContainer:
            return FilesProviderItem(trashNamed: String(localized: "Trash"))
        case .workingSet:
            throw CocoaError(.featureUnsupported)
        default:
            let item = try await find(identifier)
            guard !dismissed.hides(item) else {
                throw NSError.fileProviderErrorForNonExistentItem(withIdentifier: identifier) as NSError
            }
            return try await wrap(item)
        }
    }

    /// The server's item, or the error that says it's gone.
    func find(_ identifier: NSFileProviderItemIdentifier) async throws -> FilesItem {
        do {
            return try await api.item(FilesIdentity.serverID(identifier))
        } catch FilesError.notFound {
            throw await missing(identifier)
        }
    }

    /// The error for an item the server says it doesn't have. The system takes it off the device
    /// then, so first whether the family's files are there at all: the module turned off, the
    /// account no longer in the family or a proxy in front answer 404 too.
    func missing(_ identifier: NSFileProviderItemIdentifier) async -> NSError {
        do {
            let root = try await api.item(FilesAPI.root)
            roots.value = root.id
            guard identifier != .rootContainer else { return FilesProblem.make(.serverUnreachable) }
            return NSError.fileProviderErrorForNonExistentItem(withIdentifier: identifier) as NSError
        } catch {
            return FilesProblem.from(error)
        }
    }

    func identity() async throws -> FilesIdentity {
        if let known = roots.value { return FilesIdentity(rootID: known) }
        let root = try await api.item(FilesAPI.root)
        roots.value = root.id
        return FilesIdentity(rootID: root.id)
    }

    func wrap(_ item: FilesItem) async throws -> FilesProviderItem {
        try await wrap([item])[0]
    }

    /// The server's items as the system's. A trashed one shows at the top of the trash or in its
    /// trashed folder; where the server doesn't say which, its parent tells.
    func wrap(_ items: [FilesItem]) async throws -> [FilesProviderItem] {
        let identity = try await identity()
        var trashed = Dictionary(items.map { ($0.id, $0.trashed) }, uniquingKeysWith: { _, last in last })
        var result: [FilesProviderItem] = []
        for item in items {
            var parentTrashed = false
            if item.trashed, item.trashedWith == nil, let parent = item.parentId, parent != identity.rootID {
                if let known = trashed[parent] {
                    parentTrashed = known
                } else {
                    do { parentTrashed = try await api.item(parent).trashed } catch FilesError.notFound {}
                    trashed[parent] = parentTrashed
                }
            }
            result.append(FilesProviderItem(item, identity: identity, parentTrashed: parentTrashed, rootName: name))
        }
        return result
    }

    // MARK: Lists

    struct Page: Sendable {
        var items: [FilesProviderItem]
        var next: String?
    }

    func children(of container: NSFileProviderItemIdentifier, cursor: String?, limit: Int) async throws -> Page {
        do {
            let page = try await api.children(of: FilesIdentity.serverID(container), cursor: cursor, limit: limit)
            return Page(items: try await wrap(page.items), next: page.nextCursor)
        } catch FilesError.notFound {
            throw await missing(container)
        } catch let error as FilesError {
            // A document someone has open is enumerated too: its list is itself.
            guard case let .http(status, _) = error, (400..<500).contains(status) else { throw error }
            let item = try await find(container)
            guard !item.isFolder else { throw error }
            return Page(items: [try await wrap(item)], next: nil)
        }
    }

    func trash(cursor: String?, limit: Int) async throws -> Page {
        let page = try await api.trashed(cursor: cursor, limit: limit)
        return Page(items: try await wrap(page.items.filter { !dismissed.hides($0) }), next: page.nextCursor)
    }

    func anchor() async throws -> FilesAnchor {
        FilesAnchor(server: try await api.anchor())
    }

    struct Changes: Sendable {
        var items: [FilesProviderItem]
        var deleted: [NSFileProviderItemIdentifier]
        var anchor: FilesAnchor
        var more: Bool
    }

    func changes(since data: Data, limit: Int) async throws -> Changes {
        guard let anchor = FilesAnchor(data) else { throw FilesProblem.expired }
        let changes = try await api.changes(since: anchor.server, limit: limit)
        dismissed.forget(changes.deleted)
        let hidden = Set(changes.items.filter { dismissed.hides($0) }.map(\.id))
        return Changes(
            items: try await wrap(changes.items.filter { !hidden.contains($0.id) }),
            deleted: (changes.deleted + hidden.sorted()).map { NSFileProviderItemIdentifier($0) },
            anchor: FilesAnchor(server: changes.anchor), more: changes.more)
    }

    // MARK: Contents

    static let temporaryPrefix = "ohana-"

    func temporaryFile() throws -> URL {
        try temporaryDirectory().appending(path: Self.temporaryPrefix + UUID().uuidString, directoryHint: .notDirectory)
    }

    /// Deletes what an earlier run left in the temporary directory (it ended before the system took
    /// the file). Not recent ones: another instance may be handing them over.
    func sweep(olderThan age: TimeInterval = 3600) {
        guard let directory = try? temporaryDirectory(),
            let files = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.creationDateKey])
        else { return }
        for file in files where file.lastPathComponent.hasPrefix(Self.temporaryPrefix) {
            let created = (try? file.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
            if created.timeIntervalSinceNow < -age { try? FileManager.default.removeItem(at: file) }
        }
    }

    /// Downloads a file's current contents; the answered item is of exactly these.
    func fetch(
        _ identifier: NSFileProviderItemIdentifier, progress: Progress? = nil
    ) async throws -> (file: URL, item: FilesProviderItem) {
        var item = try await find(identifier)
        guard !item.isFolder else { throw CocoaError(.featureUnsupported) }
        let file = try temporaryFile()
        do {
            do {
                try await api.download(item.id, version: item.hash, to: file, progress: progress)
            } catch FilesError.notFound {
                // Other contents took their place in between.
                item = try await find(identifier)
                try await api.download(item.id, version: item.hash, to: file, progress: progress)
            }
            if let hash = item.hash, try FilesHash.sha256(of: file).hash != hash { throw FilesError.hashMismatch(nil) }
            let wrapped = try await wrap(item)
            try Task.checkCancellation()
            return (file, wrapped)
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }
}
