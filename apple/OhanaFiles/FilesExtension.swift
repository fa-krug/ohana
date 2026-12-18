import FileProvider
import Foundation
import os
import UniformTypeIdentifiers

/// The family's files in Finder and Files (docs/plan.md, phase 14). The system keeps a copy of the
/// tree on the device, fills in contents when they're read, and calls this for everything else. One
/// instance per domain: which server's family that is, the app left in the Keychain
/// (`FilesDomainMap`, `SharedConnection`). Only the adapter: what happens is in `FilesProvider`.
final class FilesExtension: NSObject, NSFileProviderReplicatedExtension, @unchecked Sendable {
    private static let log = Logger(subsystem: "de.fa-krug.Ohana", category: "files")

    private let domain: NSFileProviderDomain
    private let manager: NSFileProviderManager?
    private let roots = FilesProvider.Roots()
    private let walks = FilesWalks()
    private let dismissed: FilesDismissed
    private let recovery: FilesRecovery

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        nonisolated(unsafe) let manager = NSFileProviderManager(for: domain)
        self.manager = manager
        let id = domain.identifier.rawValue
        dismissed = FilesDismissed(domain: id)
        recovery = FilesRecovery(
            probe: { (try? await Self.api(id).anchor()) != nil },
            release: { code in
                Self.log.info("What waited because of \(code.rawValue) goes on")
                manager?.signalErrorResolved(NSFileProviderError(code)) { _ in }
                Self.signal(manager)
            })
        super.init()
        Task.detached(priority: .utility) { [self] in (try? connect())?.sweep() }
    }

    func invalidate() {}

    // MARK: The connection

    /// The family's files with the connection as it is now (the app may have signed in or out).
    private func connect() throws -> FilesProvider {
        let (record, api) = try Self.connection(domain.identifier.rawValue)
        nonisolated(unsafe) let manager = manager
        return FilesProvider(
            api: api, name: domain.displayName, device: record.device, roots: roots, dismissed: dismissed,
            temporaryDirectory: {
                guard let manager else { throw FilesProblem.make(.providerNotFound) }
                return try manager.temporaryDirectoryURL()
            },
            changed: { Self.signal(manager) })
    }

    private static func api(_ id: String) throws -> FilesAPI { try connection(id).1 }

    /// Not signed in, to another server than the domain's, or as someone else than it was made for:
    /// that error, until the app says it is resolved. The token never goes where it isn't for.
    private static func connection(_ id: String) throws -> (FilesDomainRecord, FilesAPI) {
        guard let record = FilesDomainMap.record(id: id), record.state == .active,
            let connection = SharedConnection.load(), connection.server == record.server
        else { throw FilesProblem.signedOut }
        return (record, FilesAPI(server: record.server, token: connection.token, familyID: record.familyID))
    }

    private static func signal(_ manager: NSFileProviderManager?) {
        manager?.signalEnumerator(for: .workingSet) { error in
            if let error { log.error("Can't signal changes: \(error.localizedDescription, privacy: .public)") }
        }
    }

    /// How a call ended, for what waits and for the log (no names: they're the family's).
    private func report(_ what: StaticString, _ problem: NSError?, stored: Bool = false) {
        guard let problem else { return recovery.succeeded(stored: stored) }
        Self.log.error("\(what, privacy: .public): \(problem.domain, privacy: .public) \(problem.code)")
        recovery.failed(problem)
    }

    // MARK: Calls

    private func run<T: Sendable>(
        _ what: StaticString, stores: Bool = false,
        _ work: @escaping @Sendable (FilesProvider, Progress) async throws -> T,
        discard: @escaping @Sendable (T) -> Void = { _ in },
        done: @escaping (Result<T, NSError>) -> Void
    ) -> Progress {
        FilesCall.run(
            { [self] progress in
                do {
                    let result = try await work(try connect(), progress)
                    report(what, nil, stored: stores)
                    return result
                } catch {
                    report(what, FilesProblem.from(error))
                    throw error
                }
            }, discard: discard, done: done)
    }

    func item(
        for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, (any Error)?) -> Void
    ) -> Progress {
        run(
            "item", { provider, _ in try await provider.item(for: identifier) },
            done: {
                switch $0 {
                case let .success(item): completionHandler(item, nil)
                case let .failure(error): completionHandler(nil, error)
                }
            })
    }

    func fetchContents(
        for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion?,
        request: NSFileProviderRequest,
        completionHandler: @escaping (URL?, NSFileProviderItem?, (any Error)?) -> Void
    ) -> Progress {
        run(
            "fetch",
            { provider, progress in
                try await provider.fetch(itemIdentifier, progress: progress)
            },
            discard: {
                // Cancelled in the last moment: the system doesn't take the file.
                try? FileManager.default.removeItem(at: $0.file)
            },
            done: {
                switch $0 {
                case let .success(fetched): completionHandler(fetched.file, fetched.item, nil)
                case let .failure(error): completionHandler(nil, nil, error)
                }
            })
    }

    func createItem(
        basedOn itemTemplate: NSFileProviderItem, fields: NSFileProviderItemFields, contents url: URL?,
        options: NSFileProviderCreateItemOptions = [], request: NSFileProviderRequest,
        completionHandler: @escaping FilesChanged
    ) -> Progress {
        let template = FilesTemplate(itemTemplate)
        return run(
            "create", stores: url != nil,
            { provider, progress in
                try await provider.create(template, fields: fields, contents: url, options: options, progress: progress)
            }, done: { Self.answer($0, completionHandler) })
    }

    // The framework's protocol.
    // swiftlint:disable:next function_parameter_count
    func modifyItem(
        _ item: NSFileProviderItem, baseVersion version: NSFileProviderItemVersion,
        changedFields: NSFileProviderItemFields, contents newContents: URL?,
        options: NSFileProviderModifyItemOptions = [], request: NSFileProviderRequest,
        completionHandler: @escaping FilesChanged
    ) -> Progress {
        let edit = FilesProvider.Edit(
            template: FilesTemplate(item), base: FilesBase(version), fields: changedFields,
            contents: newContents, options: options)
        return run(
            "modify", stores: newContents != nil,
            { provider, progress in
                try await provider.modify(edit, progress: progress)
            }, done: { Self.answer($0, completionHandler) })
    }

    /// What `createItem` and `modifyItem` answer with.
    typealias FilesChanged = (NSFileProviderItem?, NSFileProviderItemFields, Bool, (any Error)?) -> Void

    private static func answer(_ result: Result<FilesProvider.Outcome, NSError>, _ handler: FilesChanged) {
        switch result {
        case let .success(outcome): handler(outcome.item, outcome.pending, outcome.fetch, nil)
        case let .failure(error): handler(nil, [], false, error)
        }
    }

    func deleteItem(
        identifier: NSFileProviderItemIdentifier, baseVersion version: NSFileProviderItemVersion,
        options: NSFileProviderDeleteItemOptions = [], request: NSFileProviderRequest,
        completionHandler: @escaping ((any Error)?) -> Void
    ) -> Progress {
        let base = FilesBase(version), recursive = options.contains(.recursive)
        return run(
            "delete",
            { provider, _ in
                try await provider.delete(identifier, base: base, recursive: recursive)
            },
            done: {
                if case let .failure(error) = $0 { completionHandler(error) } else { completionHandler(nil) }
            })
    }

    func enumerator(
        for containerItemIdentifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest
    ) throws -> any NSFileProviderEnumerator {
        FilesEnumerator(
            containerItemIdentifier, walks: walks, report: { [self] in report("list", $0) },
            provider: { [self] in try connect() })
    }
}

#if os(macOS)
// MARK: - The system's search

/// macOS 26: Spotlight and Finder's search ask the family's server too, which knows what is in the
/// files. (iOS has no such request: the app gives Spotlight the summaries, `KnowledgeSpotlight`.)
extension FilesExtension: NSFileProviderSearching {
    func searchEnumerator(for request: NSFileProviderStringSearchRequest) -> any NSFileProviderSearchEnumerator {
        FilesSearchEnumerator(query: request.query, desired: request.desiredNumberOfResults) { [self] in
            try connect().api
        }
    }
}

private final class FilesSearchEnumerator: NSObject, NSFileProviderSearchEnumerator, @unchecked Sendable {
    private let query: String
    private let desired: Int
    private let api: @Sendable () throws -> FilesAPI
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    init(query: String, desired: Int, api: @escaping @Sendable () throws -> FilesAPI) {
        self.query = query
        self.desired = desired
        self.api = api
    }

    func invalidate() { lock.withLock { task }?.cancel() }

    func enumerateSearchResults(
        for observer: any NSFileProviderSearchEnumerationObserver, startingAt page: NSFileProviderPage?
    ) {
        // The system ends the extension when a page has more.
        let limit = min(desired > 0 ? desired : FilesSearch.maxResults, observer.maximumNumberOfResultsPerPage)
        nonisolated(unsafe) let observer = observer
        let task = Task { [self] in
            do {
                let found = try await FilesSearch(api: try api()).files(query, limit: limit)
                let results = found.prefix(max(limit, 0)).map(FilesSearchResult.init)
                if !results.isEmpty { observer.didEnumerate(results) }
                observer.finishEnumerating(upTo: nil)
            } catch {
                observer.finishEnumeratingWithError(FilesProblem.from(error))
            }
        }
        lock.withLock { self.task = task }
    }
}

private final class FilesSearchResult: NSObject, NSFileProviderSearchResult, Sendable {
    let itemIdentifier: NSFileProviderItemIdentifier
    let filename: String
    let creationDate: Date?
    let contentModificationDate: Date?
    let lastUsedDate: Date? = nil
    let contentType: UTType
    let documentSize: NSNumber?

    init(_ item: FilesItem) {
        itemIdentifier = NSFileProviderItemIdentifier(item.id)
        filename = item.name
        creationDate = item.createdAt
        contentModificationDate = item.mtime > 0 ? item.modified : nil
        contentType = FilesTypes.type(ofFile: item.name)
        documentSize = NSNumber(value: item.size)
    }
}
#endif
