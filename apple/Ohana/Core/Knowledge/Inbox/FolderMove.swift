import Foundation
import Observation

/// A move as it is kept on the device.
nonisolated struct FolderMoveJob: Codable, Equatable, Sendable {
    enum Stage: String, Codable, Sendable {
        case moving
        /// The user stopped it.
        case paused
        /// Everything that can go is gone; something stayed.
        case left
    }

    var folderID: String
    var stage = Stage.moving
    /// Files in the folder when it began.
    var total = 0
}

/// *Move to the Server*: the linked knowledge folder's files go to the server once, each original into
/// the Trash after the server confirmed it, and the folder is given up when nothing is left in it. What
/// it still has to do is kept on the device, so it goes on after an interruption or a relaunch.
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

    /// Starts the move, or goes on with it (*Continue*, *Try Again*). From here on no device reads the
    /// folder into the index: the marker says so to the others.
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

    /// Stops it; what moved stays moved, the rest stays in the folder until the user goes on.
    func pause() async {
        guard var current = job, current.stage == .moving else { return }
        current.stage = .paused
        job = current
        waiting = nil
        task?.cancel()
        await store.save(current)
    }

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

    /// What is still in the folder, for a move that stopped or left something.
    func look() async {
        await load()
        guard job != nil, !running, case let .linked(root, _) = indexer.folder.state() else { return }
        let (found, ledger) = await Self.look(at: root, ledger: KnowledgeKept<ImportLedger>(ledgerFile))
        guard job != nil, !running else { return }
        left = ImportLeft.list(found, ledger: ledger, links: true)
        remaining = found.files.count { !ledger.holds($0) }
    }

    @concurrent
    nonisolated private static func look(at root: URL, ledger: KnowledgeKept<ImportLedger>) async
        -> (look: ImportLook, ledger: ImportLedger) {
        let access = root.startAccessingSecurityScopedResource()
        defer { if access { root.stopAccessingSecurityScopedResource() } }
        return (ImportLook.at(root, takesEmpty: true), await ledger.load() ?? ImportLedger())
    }

    /// Nothing more can go now: the server hears of it, and an empty folder is given up.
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
        guard left.isEmpty else {
            await keep(.left)
            return .done
        }
        await giveUp(root)
        return .done
    }

    private func keep(_ stage: Job.Stage) async {
        guard var current = job, current.stage == .moving else { return }
        current.stage = stage
        job = current
        await store.save(current)
    }

    /// The emptied folder isn't the knowledge folder any more: its marker goes to the Trash too, the
    /// folder itself stays where it is.
    private func giveUp(_ root: URL) async {
        let trash = trash
        await Task.detached(priority: .utility) { Self.trashMarker(in: root, trash: trash) }.value
        await indexer.unlink()
        job = nil
        finished = true
        await store.save(nil)
        await KnowledgeKept<ImportLedger>(ledgerFile).save(nil)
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

    /// The settings closed: that everything moved was seen.
    func seen() {
        finished = false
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
