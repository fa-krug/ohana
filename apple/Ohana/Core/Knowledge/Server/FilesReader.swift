import Foundation
import Observation

/// What a device keeps of its reading: which files it couldn't read, and what *Read All* has left.
nonisolated struct FilesReaderKept: Codable, Equatable, Sendable {
    struct Failed: Codable, Equatable, Sendable {
        var hash: String
        var reader: Int
        /// Its text is on the server; only its pages' pictures weren't wanted.
        var sent: Bool?
        /// Its text went to a server from before the family's consent (`KnowledgeScanStatus`), without the
        /// pictures it asks for: read again once the server knows of it.
        var beforeConsent: Bool?
    }

    /// A file of *Read All*.
    struct Again: Codable, Equatable, Sendable {
        var id: String
        var path: String
    }

    /// By the file's id.
    var failed: [String: Failed] = [:]
    var again: [Again] = []
    /// How many files *Read All* began with.
    var total = 0
}

/// Reads the texts of the family's files for the server on an editor's device: the files it lists as
/// unread (GET …/unread), and all of them again for *Read All*. Each is downloaded to a temporary file,
/// read (`KnowledgeText`) and its text sent (`FilesTextSender`). What this device can't read isn't
/// tried again here until the file or the reader changes; another device may manage.
@Observable
final class FilesReader {
    typealias Kept = FilesReaderKept

    let api: FamilyAPI
    let files: FilesAPI
    let scans: FilesScanStatus
    /// What may be loaded on this connection (iOS: not in Low Data Mode nor on cellular).
    @ObservationIgnored var downloads: () -> KnowledgeDownloads = { KnowledgeDownloads.current() }

    /// The file being read, for the progress row.
    private(set) var reading = false
    /// The last run sent some text.
    private(set) var readSomething = false
    /// Files left for *Read All*.
    private(set) var againLeft = 0
    private(set) var againTotal = 0
    /// Files this device can't read, by path.
    private(set) var unreadable: [String: KnowledgeIndexer.Unreadable] = [:]

    @ObservationIgnored private var kept = Kept()
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private let store: KnowledgeKept<Kept>
    /// Bytes this run may still load.
    @ObservationIgnored private var budget: Int64?

    init(api: FamilyAPI, files: FilesAPI, scans: FilesScanStatus, directory: URL) {
        self.api = api
        self.files = files
        self.scans = scans
        store = KnowledgeKept(directory.appending(path: "read.json"))
    }

    private var sender: FilesTextSender { FilesTextSender(api: api, files: files) }

    func load() async {
        guard !loaded else { return }
        let saved = await store.load()
        guard !loaded else { return }
        loaded = true
        if let saved { kept = saved }
        counted()
    }

    private func counted() {
        againLeft = kept.again.count
        againTotal = kept.again.isEmpty ? 0 : max(kept.total, kept.again.count)
    }

    // MARK: What the server asks for

    /// Reads what is unread, then goes on with *Read All*; ends early once `pause` says so (an import
    /// waits).
    func run(pause: () -> Bool) async -> FilesWorkEnd {
        await load()
        let allowed = downloads()
        guard allowed.allowed else { return .done }
        budget = allowed.budget
        reading = true
        readSomething = false
        defer { reading = false }
        do {
            guard try await readUnread(pause: pause), try await readAgain(pause: pause) else { return .later }
            return .done
        } catch {
            return FilesWorkEnd(error)
        }
    }

    /// False when it was paused.
    private func readUnread(pause: () -> Bool) async throws -> Bool {
        var cursor: String?
        var cannot: [String: KnowledgeIndexer.Unreadable] = [:]
        repeat {
            let page = try await files.unread(reader: KnowledgeText.readerVersion,
                                              reads: KnowledgeNameText.readsBeyondOthers, cursor: cursor, limit: 100)
            for item in page.items {
                if pause() || Task.isCancelled { return false }
                if let reason = try await readOne(item, marks: page.byName == true) { cannot[item.path] = reason }
            }
            cursor = page.items.isEmpty ? nil : page.nextCursor
        } while cursor != nil
        unreadable = cannot
        return true
    }

    /// Reads one unread file; why this device can't, if so (then its name stands for its text,
    /// `byName`). A refusal of one file doesn't stop the rest.
    /// `marks`: the server keeps a name standing in apart from text.
    private func readOne(_ item: FilesItem, marks: Bool) async throws -> KnowledgeIndexer.Unreadable? {
        guard let hash = item.hash else { return nil }
        let reader = KnowledgeText.reader(forPath: item.name)
        guard KnowledgeText.canRead(URL(filePath: "/" + item.name)) else {
            return try await byName(item, hash: hash, failed: nil, reason: .format, marks: marks)
        }
        switch await afterEarlierTry(item, hash: hash, reader: reader) {
        case .leave: return nil
        case let .name(failed):
            return try await byName(item, hash: hash, failed: failed, reason: .failed, marks: marks)
        case .read: break
        }
        guard takeFromBudget(item.size) else { return nil }
        do {
            return try await readNow(item, hash: hash, reader: reader, marks: marks)
        } catch {
            // Deleted, trashed or changed meanwhile: not this file any more.
            if Self.endsRun(error) { throw error }
            return nil
        }
    }

    /// What an earlier try at the same file leaves to do.
    private enum AfterEarlierTry {
        case read
        /// Nothing for now: its text or name is with the server.
        case leave
        /// It couldn't be read, and its name isn't with the server yet.
        case name(Kept.Failed)
    }

    /// One read before the family allowed the pictures is read again once it does.
    private func afterEarlierTry(_ item: FilesItem, hash: String, reader: Int) async -> AfterEarlierTry {
        guard let failed = kept.failed[item.id], failed.hash == hash, failed.reader >= reader else { return .read }
        if failed.beforeConsent == true { return await scans.wantsWithoutConsent() ? .leave : .read }
        return failed.sent == true ? .leave : .name(failed)
    }

    /// False when the file is larger than what may still be downloaded.
    private func takeFromBudget(_ size: Int64) -> Bool {
        guard let left = budget else { return true }
        guard size <= left else { return false }
        budget = left - size
        return true
    }

    /// Downloads and reads the file and sends its text, or its name when none comes out.
    private func readNow(_ item: FilesItem, hash: String, reader: Int,
                         marks: Bool) async throws -> KnowledgeIndexer.Unreadable? {
        var failed = Kept.Failed(hash: hash, reader: reader)
        let capture = await scans.capture(for: item.name)
        guard let text = try await text(of: item.id, name: item.name, hash: hash, capture: capture) else {
            return try await byName(item, hash: hash, failed: failed, reason: .failed, marks: marks)
        }
        let complete = try await sender.send(text, for: item.id, hash: hash)
        readSomething = true
        failed.sent = true
        if reader > 1, capture == .none, await scans.wantsWithoutConsent() { failed.beforeConsent = true }
        // The pictures weren't taken as the family no longer allows them: offered again once it does.
        let disallowed = complete ? false : await scans.capture(for: item.name, forced: true) == .none
        // Pictures it doesn't want or won't get: it would ask for the same file again and again.
        await remember((complete || disallowed) && failed.beforeConsent == nil ? nil : failed, for: item.id)
        return nil
    }

    /// A file this device can't read: not tried again while it is the same (`failed`), and its name,
    /// folders and tags go to the server as its text (`KnowledgeNameText`), so it is found all the same:
    /// for good where no device of the family reads it, else (a Word file on an iPhone) until a device
    /// that does sends its text, where the server keeps the two apart (`marks`).
    private func byName(_ item: FilesItem, hash: String, failed: Kept.Failed?, reason: KnowledgeIndexer.Unreadable,
                        marks: Bool) async throws -> KnowledgeIndexer.Unreadable {
        if let failed { await remember(failed, for: item.id) }
        guard let use = KnowledgeNameText.use(for: reason, path: item.name, marks: marks) else { return reason }
        let text = FilesReadText(pages: KnowledgeNameText.pages(path: item.path, tags: item.tags),
                                 reader: KnowledgeText.reader(forPath: item.name), checkedScans: true,
                                 byName: use == .untilRead)
        do {
            try await sender.send(text, for: item.id, hash: hash)
        } catch {
            // Deleted, trashed or changed meanwhile: not this file any more.
            if Self.endsRun(error) { throw error }
            return reason
        }
        readSomething = true
        if var failed {
            failed.sent = true
            await remember(failed, for: item.id)
        }
        return reason
    }

    /// Whether `error` is about the connection or the account rather than one file.
    private static func endsRun(_ error: any Error) -> Bool {
        if error is CancellationError || APIError.isTemporary(error) { return true }
        guard let error = error as? FilesError else { return false }
        if case .forbidden = error { return true }
        return error == .unauthorized || error.isTemporary
    }

    private func remember(_ failed: Kept.Failed?, for id: String) async {
        guard kept.failed[id] != failed else { return }
        kept.failed[id] = failed
        await store.save(kept)
    }

    /// The text of the file, downloaded for it; nil when none came out.
    private func text(of id: String, name: String, hash: String?,
                      capture: KnowledgeText.ScanCapture) async throws -> FilesReadText? {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "KnowledgeReading/\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let ext = (name as NSString).pathExtension
        let file = folder.appending(path: ext.isEmpty ? "file" : "file.\(ext)", directoryHint: .notDirectory)
        try await files.download(id, version: hash, to: file)
        return await Self.read(file, name: name, capture: capture)
    }

    /// Reads a file that is on the device; nil when no text comes out (or its kind isn't read here).
    @concurrent
    nonisolated static func read(_ file: URL, name: String,
                                 capture: KnowledgeText.ScanCapture) async -> FilesReadText? {
        let reading = await KnowledgeText.read(file, capture: capture)
        guard case let .pages(pages) = reading.outcome else { return nil }
        return FilesReadText(pages: pages, scans: reading.scans, reader: KnowledgeText.reader(forPath: name),
                             checkedScans: capture == .all)
    }

    // MARK: Reading again

    /// *Read Again* (`assistant`: with every page's picture to the family's AI), now and whatever the
    /// connection costs: the user asked.
    func reread(_ id: String, assistant: Bool) async throws -> KnowledgeIndexer.RereadOutcome {
        await load()
        let item = try await files.item(id)
        guard let hash = item.hash, KnowledgeText.canRead(URL(filePath: "/" + item.name)) else {
            return .unreadable(.format)
        }
        reading = true
        defer { reading = false }
        let capture = await scans.capture(for: item.name, forced: assistant)
        guard let text = try await text(of: id, name: item.name, hash: hash, capture: capture) else {
            return .unreadable(.failed)
        }
        try await sender.send(text, for: id, hash: hash, again: true, forced: assistant)
        readSomething = true
        unreadable[item.path] = nil
        await remember(nil, for: id)
        return .sent
    }

    /// *Read All*: every file of the knowledge base is put down to be read again; `run` does it.
    func readAll() async throws {
        await load()
        var all: [Kept.Again] = []
        var cursor: String?
        repeat {
            let query = KnowledgeDocumentQuery().items(cursor: cursor, limit: 200)
            let page: KnowledgeDocumentsPage = try await api.get("/knowledge/documents", query: query)
            all += page.documents.compactMap { document in
                document.nodeId.map { Kept.Again(id: $0, path: document.path) }
            }
            cursor = page.documents.isEmpty ? nil : page.nextCursor
        } while cursor != nil
        kept.again = all
        kept.total = all.count
        kept.failed = [:]
        counted()
        await store.save(kept)
    }

    /// False when it was paused.
    private func readAgain(pause: () -> Bool) async throws -> Bool {
        while let next = kept.again.first {
            if pause() || Task.isCancelled { return false }
            do {
                if case let .unreadable(reason) = try await reread(next.id, assistant: false) {
                    unreadable[next.path] = reason
                }
            } catch {
                if Self.endsRun(error) { throw error }
            }
            reading = true
            // Asked for anew meanwhile: that list counts.
            if kept.again.first == next { kept.again.removeFirst() }
            counted()
            await store.save(kept)
        }
        return true
    }
}
