import Foundation
import Observation

/// What an editor's device does for the family's files on the server: imports its inbox, moves the
/// linked folder over (once), reads the texts the server asks for and sends scans. One per family
/// (`FamilyContext.knowledgeFiles`), one piece of work at a time, imports before reading. Asked for at
/// launch, when the app is active again, on the Mac as files arrive and every 15 minutes, and by the
/// settings; an outage is tried again with a growing pause and when the connection is back.
@Observable
final class KnowledgeServerFiles {
    /// What the user asked for, beyond what is due anyway.
    struct Demand: OptionSet {
        let rawValue: Int
        /// *Import Now*.
        static let importing = Demand(rawValue: 1)
        /// *Read Now*.
        static let reading = Demand(rawValue: 2)
    }

    let api: FamilyAPI
    let files: FilesAPI
    let inbox: KnowledgeInbox
    let move: FolderMove
    let reader: FilesReader
    let scans: ScanOutbox
    let scanStatus: FilesScanStatus
    /// Whether the server has backed up what this device put in the Trash.
    let backup: ImportBackup

    /// The family's documents changed (`FamilyContext.didChange`), said at most every few seconds.
    @ObservationIgnored var changed: () -> Void = {}
    /// The account (still) edits the family and the server (still) keeps its files.
    @ObservationIgnored var isAllowed: () -> Bool = { true }
    /// The server is asked for unread files at most this often, unless something new is known.
    @ObservationIgnored var readInterval: TimeInterval = 5 * 60
    @ObservationIgnored var changeDelay = Duration.seconds(3)

    /// Something is being imported, moved or read.
    private(set) var working = false

    @ObservationIgnored private var lane: Task<Void, Never>?
    @ObservationIgnored private var waiting: Demand?
    @ObservationIgnored private var lastRead: Date?
    @ObservationIgnored private var retryDelay: Double = 2
    @ObservationIgnored private var retryWait: Task<Void, Never>?
    @ObservationIgnored private var changeWait: Task<Void, Never>?
    @ObservationIgnored private let signOuts = KnowledgeDiskGate.signOuts.current
    @ObservationIgnored private var stopped = false
    #if os(macOS)
    @ObservationIgnored private var watcher: InboxWatcher?
    #endif

    /// Where a family's parts keep their files, and how an original gets into the Trash.
    struct Places {
        var directory: URL
        var scans: URL
        var defaults = UserDefaults.standard
        var trash: @Sendable (URL) throws -> Void = { try ImportTrash.move($0) }

        init(directory: URL, scans: URL) {
            self.directory = directory
            self.scans = scans
        }

        init(location: KnowledgeLocation) {
            self.init(directory: location.directory(), scans: ScanOutbox.directory(for: location))
        }
    }

    init(api: FamilyAPI, files: FilesAPI, indexer: KnowledgeIndexer, places: Places? = nil) {
        self.api = api
        self.files = files
        let location = indexer.folder.location
        let places = places ?? Places(location: location)
        let status = FilesScanStatus(api: api)
        scanStatus = status
        let folder = InboxFolder(location: location, defaults: places.defaults)
        inbox = KnowledgeInbox(api: api, files: files, folder: folder, directory: places.directory, scans: status,
                               trash: places.trash)
        move = FolderMove(api: api, files: files, indexer: indexer, directory: places.directory, trash: places.trash)
        reader = FilesReader(api: api, files: files, scans: status, directory: places.directory)
        scans = ScanOutbox(files: files, directory: places.scans)
        backup = ImportBackup(directory: places.directory) { await api.serverTime() }
        indexer.files = files
        connect()
    }

    private func connect() {
        inbox.changed = { [weak self] in self?.changedSoon(unread: true) }
        move.changed = { [weak self] in self?.changedSoon(unread: true) }
        inbox.trashed = { [weak self] in await self?.backup.trashed() }
        move.trashed = { [weak self] in await self?.backup.trashed() }
        scans.sent = { [weak self] in self?.changedSoon(unread: true) }
        Connectivity.shared.whenReconnected { [weak self] in self?.reconnected() }
    }

    private var closed: Bool { stopped || signOuts != KnowledgeDiskGate.signOuts.current }

    private func changedSoon(unread: Bool) {
        if unread { lastRead = nil }
        guard changeWait == nil else { return }
        let delay = changeDelay
        changeWait = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            changeWait = nil
            changed()
        }
    }

    // MARK: Working

    /// Does what is due; asked again meanwhile, it goes round once more. Returns once nothing is left.
    func sync(_ demand: Demand = []) async {
        guard !closed, isAllowed() else { return }
        waiting = (waiting ?? []).union(demand)
        sendScans()
        if let lane {
            await lane.value
            return
        }
        let task = Task {
            working = true
            await watch()
            while let next = waiting, !closed, !Task.isCancelled {
                waiting = nil
                await pass(next)
            }
            working = false
            lane = nil
        }
        lane = task
        await task.value
    }

    private func pass(_ demand: Demand) async {
        var ends: [FilesWorkEnd] = []
        await move.load()
        if move.isActive { ends.append(await move.run()) }
        if closed { return }
        ends.append(await inbox.run(asked: demand.contains(.importing)))
        if closed { return }
        await reader.load()
        if demand.contains(.reading) || reader.againLeft > 0 || readingIsDue {
            let end = await reader.run { self.waiting != nil || self.closed }
            if end == .done { lastRead = Date() }
            if reader.readSomething { changedSoon(unread: false) }
            ends.append(end)
        }
        settle(ends)
    }

    private var readingIsDue: Bool {
        guard let lastRead else { return true }
        return Date().timeIntervalSince(lastRead) >= readInterval
    }

    /// An outage is tried again after a pause.
    private func settle(_ ends: [FilesWorkEnd]) {
        let outage = ends.contains { if case .outage = $0 { true } else { false } }
        guard outage, !closed else {
            retryDelay = 2
            return
        }
        scheduleRetry()
    }

    private func scheduleRetry() {
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, KnowledgeIndexer.maxRetryDelay)
        retryWait?.cancel()
        retryWait = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            retryWait = nil
            await sync()
        }
    }

    private func reconnected() {
        guard !closed, retryWait != nil || !scans.waiting.isEmpty else { return }
        retryDelay = 2
        retryWait?.cancel()
        retryWait = nil
        Task { await sync() }
    }

    /// The scans go beside everything else: there are few, and someone just made them.
    private func sendScans() {
        guard !scans.sending else { return }
        Task {
            if case .outage = await scans.flush(), !closed { scheduleRetry() }
        }
    }

    /// The system gave the app a moment in the background (iOS): the inbox and the scans, nothing that
    /// takes long. Cancelling the task ends it.
    func runInBackground() async {
        guard !closed, isAllowed(), lane == nil else { return }
        let task = Task {
            _ = await scans.flush()
            if !Task.isCancelled { _ = await inbox.run(reads: false) }
            lane = nil
        }
        lane = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    // MARK: Asked for

    /// *Move to the Server*, *Continue*, *Try Again*.
    func startMove() async throws {
        try await move.start()
        Task { await sync() }
    }

    /// A letter or receipt just scanned: kept on the device, then sent.
    func send(_ scan: ScanToSend) async throws {
        try await scans.add(scan)
        sendScans()
    }

    func chooseInbox(_ url: URL) async throws {
        try await inbox.choose(url)
        Task { await sync(.importing) }
    }

    func removeInbox() async {
        await inbox.remove()
        await watch()
    }

    /// The account signed out, or the family's context went: nothing more happens here.
    func stop() {
        stopped = true
        lane?.cancel()
        retryWait?.cancel()
        changeWait?.cancel()
        #if os(macOS)
        watcher = nil
        #endif
    }

    // MARK: Watching

    /// On the Mac the inbox is watched while the app runs.
    private func watch() async {
        #if os(macOS)
        let url = closed ? nil : await inbox.folder.current().url
        guard watcher?.folder != url else { return }
        watcher = url.flatMap { url in
            InboxWatcher(folder: url) { [weak self] in
                guard let self else { return }
                Task { await self.sync() }
            }
        }
        #endif
    }

    /// Signed out: the inboxes are forgotten, and what was loaded from the server goes. (What is kept of
    /// each family goes with its knowledge folder, `KnowledgeFolder.removeAll`; scans not sent yet stay.)
    static func removeAll(server: URL) {
        InboxFolder.removeAll(server: server)
        FilesCache(server: server).clear()
    }
}
