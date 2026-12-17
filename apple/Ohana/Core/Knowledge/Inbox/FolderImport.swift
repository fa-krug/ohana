import Foundation

/// Goes through a folder whose files go to the server (an inbox, or the linked folder as it moves):
/// looks at it, takes what is finished, asks iCloud for what isn't on the device, and looks again after
/// a pause while something is still settling. Files that can't be taken are kept in the ledger, so they
/// aren't tried again until they change.
final class FolderImport {
    /// How often a run looks again while files settle or load, without anything finished in between.
    static let maxPauses = 12

    let root: URL
    let importer: FileImporter
    private let store: KnowledgeKept<ImportLedger>
    private(set) var ledger = ImportLedger()
    /// The folder as the last look found it.
    private(set) var look = ImportLook()
    /// How often a file changed while it was sent, by path.
    private var changes: [String: Int] = [:]
    private var steadiness: ImportSteadiness

    var downloads: () -> KnowledgeDownloads = { KnowledgeDownloads.current() }
    /// Nothing is sent in Low Data Mode unless the user asked.
    var mayUpload: () -> Bool = { true }
    /// Files left to take, whenever that changes.
    var progressed: (_ left: Int) -> Void = { _ in }
    /// A file reached the server and left the folder.
    var taken: (FilesItem, FilesReadText?) async -> Void = { _, _ in }

    /// `interval`: how long a file has to stay the same, and the pause between two looks.
    init(root: URL, importer: FileImporter, ledger file: URL,
         interval: TimeInterval = ImportSteadiness.defaultInterval) {
        self.root = root
        self.importer = importer
        store = KnowledgeKept(file)
        steadiness = ImportSteadiness(interval: interval)
    }

    func load() async {
        if let saved = await store.load() { ledger = saved }
    }

    /// What stays in the folder, and why.
    func left(links: Bool) -> [ImportLeft] {
        ImportLeft.list(look, ledger: ledger, links: links)
    }

    /// Takes everything that can be taken. `retry`: also what couldn't be before (the user asked).
    func run(retry: Bool = false) async -> FilesWorkEnd {
        if retry { ledger.stuck = [:] }
        var pauses = 0
        while true {
            let (ready, settling) = await lookAgain()
            guard !Task.isCancelled, importer.isCurrent() else { return await finish(.later) }
            if !ready.isEmpty {
                guard mayUpload() else { return await finish(.later) }
                pauses = 0
                if let end = await take(ready) { return await finish(end) }
                continue
            }
            guard settling, pauses < Self.maxPauses else { return await finish(.done) }
            pauses += 1
            do {
                try await Task.sleep(for: .seconds(max(steadiness.interval, 0.01)))
            } catch {
                return await finish(.later)
            }
        }
    }

    /// The files to take now, and whether others aren't finished or on the device yet.
    private func lookAgain() async -> (ready: [KnowledgeLocalFile], settling: Bool) {
        let root = root, empty = importer.source == .folder
        look = await Self.look(root, takesEmpty: empty)
        ledger.keep(look.files)
        let open = look.files.filter { !ledger.holds($0) }
        let ready = steadiness.settled(open, now: Date())
        let wanted = ImportDownloads.wanted(open, downloads: downloads())
        await Self.load(wanted.map(\.url))
        progressed(open.count)
        let waiting = open.contains(where: \.downloaded) || !wanted.isEmpty
        return (ready, waiting)
    }

    @concurrent
    private static func look(_ root: URL, takesEmpty: Bool) async -> ImportLook {
        ImportLook.at(root, takesEmpty: takesEmpty)
    }

    /// Asks iCloud for files that aren't on the device; they are taken once they are.
    @concurrent
    private static func load(_ urls: [URL]) async {
        for url in urls { try? FileManager.default.startDownloadingUbiquitousItem(at: url) }
    }

    /// Takes `files` one after the other; how the run ends when it can't go on.
    private func take(_ files: [KnowledgeLocalFile]) async -> FilesWorkEnd? {
        for (index, file) in files.enumerated() {
            if Task.isCancelled { return .later }
            progressed(files.count - index)
            switch await importer.take(file) {
            case let .taken(item, _, text):
                ledger.took(file.path)
                changes[file.path] = nil
                await store.save(ledger)
                await taken(item, text)
            case .changed:
                changed(file)
            case let .stuck(stuck):
                ledger.stuck[file.path] = stuck
                await store.save(ledger)
            case let .outage(message):
                return .outage(message)
            case let .refused(message):
                return .refused(message)
            case .stopped:
                return .later
            }
        }
        return nil
    }

    /// The file isn't what it was: it settles again, a few times at most.
    private func changed(_ file: KnowledgeLocalFile) {
        steadiness.forget(file.path)
        changes[file.path, default: 0] += 1
        guard changes[file.path, default: 0] >= 3 else { return }
        changes[file.path] = nil
        ledger.stuck[file.path] = .init(problem: .changing, size: file.size, mtime: file.mtime)
    }

    /// The emptied subfolders go too, and what is known is kept.
    private func finish(_ end: FilesWorkEnd) async -> FilesWorkEnd {
        guard importer.isCurrent() else { return end }
        let folders = ledger.emptied, root = root, trash = importer.trash
        if !folders.isEmpty {
            await Self.sweep(folders, in: root, trash: trash)
            ledger.emptied = []
        }
        look = await Self.look(root, takesEmpty: importer.source == .folder)
        ledger.lastRun = Date()
        await store.save(ledger)
        return end
    }

    @concurrent
    private static func sweep(_ folders: Set<String>, in root: URL, trash: @Sendable (URL) throws -> Void) async {
        ImportTrash.emptied(folders, in: root, trash: trash)
    }
}
