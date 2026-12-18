import FileProvider
import Foundation
import Synchronization

/// Lists a folder, the trash or the working set (all of the family's files: that's how Spotlight
/// knows their names), and what changed. The system asks only the working set for changes.
nonisolated final class FilesEnumerator: NSObject, NSFileProviderEnumerator, Sendable {
    /// A page of the server's lists.
    static let pageSize = 200
    /// What one page of the working set may take.
    static let maxRequests = 20
    static let maxTime = Duration.seconds(2)

    private let container: NSFileProviderItemIdentifier
    private let provider: @Sendable () throws -> FilesProvider
    private let report: @Sendable (NSError?) -> Void
    private let walks: FilesWalks
    private let tasks = Mutex<[UUID: Task<Void, Never>]>([:])

    /// `walks`: shared by a domain's enumerators, so that another one can go on with a page.
    /// `report`: hears how each call ended (nil: well).
    init(
        _ container: NSFileProviderItemIdentifier, walks: FilesWalks = FilesWalks(),
        report: @escaping @Sendable (NSError?) -> Void = { _ in },
        provider: @escaping @Sendable () throws -> FilesProvider
    ) {
        self.container = container
        self.walks = walks
        self.report = report
        self.provider = provider
    }

    func invalidate() {
        let running = tasks.withLock { tasks in
            defer { tasks = [:] }
            return Array(tasks.values)
        }
        running.forEach { $0.cancel() }
    }

    private func run(_ work: @escaping @Sendable () async -> Void) {
        let id = UUID()
        tasks.withLock { tasks in
            tasks[id] = Task {
                await work()
                self.tasks.withLock { $0[id] = nil }
            }
        }
    }

    // MARK: Items

    func enumerateItems(for observer: any NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        let limit = Self.limit(observer.suggestedPageSize)
        nonisolated(unsafe) let observer = observer
        let token = FilesPageToken.decode(page.rawValue)
        run { [self] in
            do {
                let result = try await items(token: token, limit: limit)
                if !result.items.isEmpty { observer.didEnumerate(result.items) }
                observer.finishEnumerating(upTo: result.next.map { NSFileProviderPage(FilesPageToken.encode($0)) })
                report(nil)
            } catch {
                let problem = FilesProblem.from(error)
                observer.finishEnumeratingWithError(problem)
                report(problem)
            }
        }
    }

    private func items(token: String?, limit: Int) async throws -> FilesProvider.Page {
        let provider = try provider()
        switch container {
        case .trashContainer:
            return try await provider.trash(cursor: token, limit: limit)
        case .workingSet:
            return try await walk(provider, token: token, limit: limit)
        default:
            return try await provider.children(of: container, cursor: token, limit: limit)
        }
    }

    private func walk(_ provider: FilesProvider, token: String?, limit: Int) async throws -> FilesProvider.Page {
        // A walk this process knows nothing of: the system starts over.
        guard var walk = token.map(walks.walk) ?? FilesWalk() else { throw FilesProblem.make(.pageExpired) }
        let start = ContinuousClock.now
        var items: [FilesProviderItem] = []
        var requests = 0
        // The system gives a page a few seconds: after some folders or some time it gets what there is,
        // perhaps nothing yet, and goes on from the token.
        while items.count < limit, requests < Self.maxRequests, start.duration(to: .now) < Self.maxTime {
            try Task.checkCancellation()
            requests += 1
            guard try await step(&walk, provider, limit: limit, into: &items) else {
                return FilesProvider.Page(items: items, next: nil)
            }
        }
        return FilesProvider.Page(items: items, next: walks.keep(walk))
    }

    /// The next request of a walk; false at its end.
    private func step(
        _ walk: inout FilesWalk, _ provider: FilesProvider, limit: Int,
        into items: inout [FilesProviderItem]
    ) async throws -> Bool {
        guard let folder = walk.folders.first else {
            let page = try await provider.trash(cursor: walk.cursor, limit: limit)
            items += page.items
            walk.cursor = page.next
            return page.next != nil
        }
        var page = FilesProvider.Page(items: [], next: nil)
        do {
            page = try await provider.children(of: folder, cursor: walk.cursor, limit: limit)
        } catch  where FilesProblem.isGone(error) && folder != .rootContainer {
            // Deleted meanwhile; the changes that follow the list say so.
        }
        items += page.items
        walk.folders += page.items.filter { $0.contentType == .folder }.map(\.itemIdentifier)
        walk.cursor = page.next
        if page.next == nil { walk.folders.removeFirst() }
        return true
    }

    // MARK: Changes

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        nonisolated(unsafe) let done = completionHandler
        // Not cancelled with the enumerator: the handler has to be called.
        let provider = provider
        Task {
            do {
                done(NSFileProviderSyncAnchor(try await provider().anchor().data))
            } catch {
                done(nil)
            }
        }
    }

    func enumerateChanges(for observer: any NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        let limit = Self.limit(observer.suggestedBatchSize)
        nonisolated(unsafe) let observer = observer
        run { [self] in
            do {
                let changes = try await provider().changes(since: anchor.rawValue, limit: limit)
                let items =
                    container == .workingSet
                    ? changes.items
                    : changes.items.filter {
                        $0.parentItemIdentifier == container || $0.itemIdentifier == container
                    }
                if !items.isEmpty { observer.didUpdate(items) }
                if !changes.deleted.isEmpty { observer.didDeleteItems(withIdentifiers: changes.deleted) }
                observer.finishEnumeratingChanges(
                    upTo: NSFileProviderSyncAnchor(changes.anchor.data), moreComing: changes.more)
                report(nil)
            } catch {
                let problem = FilesProblem.from(error)
                observer.finishEnumeratingWithError(problem)
                report(problem)
            }
        }
    }

    /// The system's suggestion within what the server gives at once (it enforces at most 100 times
    /// its own).
    static func limit(_ suggested: Int?) -> Int {
        guard let suggested, suggested > 0 else { return pageSize }
        return min(max(suggested, 20), pageSize)
    }
}

/// How far a walk through all folders is.
nonisolated struct FilesWalk: Sendable {
    /// Still to list; then the trash.
    var folders: [NSFileProviderItemIdentifier] = [.rootContainer]
    /// Within the first of them (or the trash).
    var cursor: String?
}

/// The walks under way, by the token of their next page: the system's page has room for 500 bytes.
/// A token stays good (the system may ask for a page again); only the last few are kept.
nonisolated final class FilesWalks: Sendable {
    private static let maxKept = 12
    private let kept = Mutex<[(token: String, walk: FilesWalk)]>([])

    func keep(_ walk: FilesWalk) -> String {
        let token = UUID().uuidString
        kept.withLock { kept in
            kept.append((token, walk))
            kept.removeFirst(max(0, kept.count - Self.maxKept))
        }
        return token
    }

    func walk(_ token: String) -> FilesWalk? { kept.withLock { kept in kept.first { $0.token == token }?.walk } }
}

/// A server's cursor as the system's page. The system's own first pages don't have the mark.
nonisolated enum FilesPageToken {
    private static let mark = "ohana:"

    static func encode(_ cursor: String) -> Data { Data((mark + cursor).utf8) }

    static func decode(_ page: Data) -> String? {
        guard let text = String(bytes: page, encoding: .utf8) else { return nil }
        return text.hasPrefix(mark) ? String(text.dropFirst(mark.count)) : nil
    }
}
