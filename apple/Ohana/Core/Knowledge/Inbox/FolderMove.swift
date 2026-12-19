import Foundation
import Observation

/// A move as it is kept on the device.
nonisolated struct FolderMoveJob: Codable, Equatable, Sendable {
    enum Stage: String, Codable, Sendable {
        case moving
        /// Stopped (an older version's *Stop*): goes on at the next start.
        case paused
        /// Something stayed (an older version kept the folder for it): goes on at the next start.
        case left
    }

    var folderID: String
    var stage = Stage.moving
    /// Files in the folder when it began.
    var total = 0
}

/// The linked knowledge folder's files go to the server once the server keeps the family's files (started
/// by `KnowledgeServerFiles` without asking), each original into the Trash after the server confirmed it,
/// with its Finder tags and the names of the folders it was in as tags (the server keeps no folders); the
/// server's documents keep their text and summaries (`source: folder`). Once everything that can go went,
/// the folder isn't the knowledge folder any more and becomes
/// the family's inbox on this device (`emptied`): what stayed in it is the inbox's to import. What it
/// still has to do is kept on the device, so it goes on after an interruption or a relaunch.
@Observable
final class FolderMove {
    typealias Job = FolderMoveJob

    private(set) var job: Job?
    /// Files still to go in the run under way.
    private(set) var remaining = 0
    /// Why it waits (no connection, no room on the server, a connection that costs).
    private(set) var waiting: String?
    /// What stayed, and why.
    private(set) var left: [ImportLeft] = []
    private(set) var running = false
    /// The last move ended with nothing left, since the app started.
    private(set) var finished = false

    let files: FilesAPI
    private let api: FamilyAPI
    private let indexer: KnowledgeIndexer
    private let ledgerFile: URL
    @ObservationIgnored private let store: KnowledgeKept<Job>
    @ObservationIgnored let trash: @Sendable (URL) throws -> Void
    @ObservationIgnored var interval = ImportSteadiness.defaultInterval
    @ObservationIgnored var downloads: () -> KnowledgeDownloads = { KnowledgeDownloads.current() }
    /// An original went into the Trash.
    @ObservationIgnored var trashed: () async -> Void = {}
    /// Something moved.
    @ObservationIgnored var changed: () -> Void = {}
    /// The move is over and the folder given up, within its security scope: it becomes the inbox.
    @ObservationIgnored var emptied: (URL) async -> Void = { _ in }
    @ObservationIgnored private let signOuts = KnowledgeDiskGate.signOuts.current
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var task: Task<FilesWorkEnd, Never>?

    init(api: FamilyAPI, files: FilesAPI, indexer: KnowledgeIndexer, directory: URL,
         trash: @escaping @Sendable (URL) throws -> Void) {
        self.api = api
        self.files = files
        self.indexer = indexer
        self.trash = trash
        ledgerFile = directory.appending(path: "move-files.json")
        store = KnowledgeKept(directory.appending(path: "move.json"))
    }

    /// It goes on by itself.
    var isActive: Bool { job?.stage == .moving }
    /// Moved so far, of the files there were.
    var done: Int { max(0, (job?.total ?? 0) - remaining) }

    func load() async {
        guard !loaded else { return }
        let saved = await store.load()
        guard !loaded else { return }
        loaded = true
        job = saved
    }

    // MARK: Starting and stopping

    /// Starts the move, or goes on with one that stopped. From here on no device reads the folder into
    /// the index: the marker says so to the others.
    func start() async throws {
        await load()
        guard case let .linked(root, folderID) = indexer.folder.state() else { throw KnowledgeFolderError.missing }
        let location = indexer.folder.location
        let access = root.startAccessingSecurityScopedResource()
        defer { if access { root.stopAccessingSecurityScopedResource() } }
        indexer.suspend()
        let marker = KnowledgeMarker(server: location.server, familyId: location.familyID, folderId: folderID,
                                     moving: true)
        try await Task.detached(priority: .userInitiated) { try marker.write(in: root) }.value
        indexer.folder.markMoved()
        var next = job ?? Job(folderID: folderID)
        next.stage = .moving
        job = next
        finished = false
        waiting = nil
        await store.save(next)
        retry = true
    }

    /// The next run also tries what couldn't be moved before.
    @ObservationIgnored private var retry = false

    // MARK: Moving

    /// Moves what is there; only while `isActive`.
    func run() async -> FilesWorkEnd {
        await load()
        guard isActive, !running else { return .done }
        guard case let .linked(root, _) = indexer.folder.state() else {
            // Removed from this device, or it can't be found: nothing to go on with.
            if case .missing = indexer.folder.state() { waiting = KnowledgeFolderError.missing.localizedDescription }
            return .done
        }
        guard downloads().allowed else {
            waiting = String(localized: "It goes on once there’s a connection without limits.")
            return .done
        }
        running = true
        defer { running = false }
        let work = Task { await move(root) }
        task = work
        let end = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        task = nil
        return end
    }

    private func move(_ root: URL) async -> FilesWorkEnd {
        let access = root.startAccessingSecurityScopedResource()
        defer { if access { root.stopAccessingSecurityScopedResource() } }
        waiting = nil
        let signOuts = signOuts
        var importer = FileImporter(api: files, source: .folder, trash: trash)
        importer.isCurrent = { KnowledgeDiskGate.signOuts.current == signOuts }
        let work = FolderImport(root: root, importer: importer, ledger: ledgerFile, interval: interval)
        await work.load()
        // The user started it: no budget, only the kind of connection counts.
        let downloads = downloads
        work.downloads = { downloads().allowed ? .unlimited : .none }
        work.mayUpload = { downloads().allowed }
        work.progressed = { [weak self] in self?.counted($0) }
        work.taken = { [weak self] _, _ in
            await self?.trashed()
            self?.changed()
        }
        let retrying = retry
        retry = false
        let end = await work.run(retry: retrying)
        left = work.left(links: true)
        switch end {
        case .done: return await ended(root, work: work)
        case let .outage(message), let .refused(message): waiting = message
        case .later: break
        }
        return end
    }

    private func counted(_ count: Int) {
        remaining = count
        guard var current = job, current.total < count else { return }
        current.total = count
        job = current
        let store = store
        Task { await store.save(current) }
    }

    /// Nothing more can go now: the server hears of it, and the folder is given up; what stayed in it
    /// is the inbox's.
    private func ended(_ root: URL, work: FolderImport) async -> FilesWorkEnd {
        guard let current = job else { return .done }
        do {
            try await api.finishFolderMove(folderID: current.folderID)
        } catch {
            let message = error.localizedDescription
            waiting = message
            return APIError.isTemporary(error) ? .outage(message) : .refused(message)
        }
        // Files iCloud still loads: on with them later.
        let open = work.look.files.filter { !work.ledger.holds($0) }
        guard open.isEmpty else {
            waiting = String(localized: "\(open.count) files wait to be loaded from iCloud.")
            return .outage(waiting ?? "")
        }
        await giveUp(root)
        return .done
    }

    /// The folder isn't the knowledge folder any more: its marker goes to the Trash too, the folder
    /// itself stays where it is and becomes the inbox.
    private func giveUp(_ root: URL) async {
        let trash = trash
        await Task.detached(priority: .utility) { Self.trashMarker(in: root, trash: trash) }.value
        await indexer.unlink()
        job = nil
        finished = true
        left = []
        await store.save(nil)
        await KnowledgeKept<ImportLedger>(ledgerFile).save(nil)
        await emptied(root)
        changed()
    }

    nonisolated private static func trashMarker(in root: URL, trash: @Sendable (URL) throws -> Void) {
        let file = root.appending(path: KnowledgeMarker.fileName, directoryHint: .notDirectory)
        NSFileCoordinator().coordinate(writingItemAt: file, options: .forDeleting, error: nil) { url in
            do {
                try trash(url)
            } catch {
                KnowledgeFolder.log.error("Marker kept: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// The folder was removed from this device by hand.
    func forget() async {
        task?.cancel()
        job = nil
        left = []
        waiting = nil
        await store.save(nil)
        await KnowledgeKept<ImportLedger>(ledgerFile).save(nil)
    }
}
