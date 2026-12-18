import Foundation
import Observation

/// The inbox of one family on this device: a folder whose files are imported into the family's files
/// without asking, then put in the Trash (`FileImporter`). Its texts are read here at once. Runs when
/// the app starts and becomes active, on the Mac as files arrive and every 15 minutes, on iOS also in
/// the app's background refresh (`KnowledgeServerFiles` calls `run`).
@Observable
final class KnowledgeInbox {
    enum Phase: Equatable {
        case idle
        /// Looking, or waiting for files to finish.
        case looking
        case importing(left: Int)
        /// It can't go on now (no connection, no room on the server); tried again by itself.
        case waiting(String)
        /// The folder can't be used (any more).
        case failed(String)
    }

    let folder: InboxFolder
    let files: FilesAPI
    private let api: FamilyAPI
    private let sender: FilesTextSender
    private let scans: FilesScanStatus
    private let ledgerFile: URL

    /// Puts an original in the Trash; the tests pass their own.
    @ObservationIgnored let trash: @Sendable (URL) throws -> Void
    @ObservationIgnored var interval = ImportSteadiness.defaultInterval
    @ObservationIgnored var downloads: () -> KnowledgeDownloads = { KnowledgeDownloads.current() }
    /// The tags a file may be given: the family's existing ones.
    @ObservationIgnored var tags: @MainActor () async -> [String]
    /// The family's names, whose tags suit a file that mentions them.
    @ObservationIgnored var names: @MainActor () async -> [String]
    /// Both as this run found them: a folder of scans asks once.
    @ObservationIgnored private var filing: (tags: [String], names: [String])?
    /// An original went into the Trash.
    @ObservationIgnored var trashed: () async -> Void = {}
    /// Something was imported.
    @ObservationIgnored var changed: () -> Void = {}
    @ObservationIgnored private let signOuts = KnowledgeDiskGate.signOuts.current
    /// Grows when the folder is chosen anew or removed: an import of the one before ends.
    @ObservationIgnored private let gate = KnowledgeDiskGate()

    private(set) var phase: Phase = .idle
    private(set) var lastRun: Date?
    /// Files taken by the runs since the app started.
    private(set) var imported = 0
    /// What stays in the folder, and why.
    private(set) var left: [ImportLeft] = []
    /// Grows when the folder changes: the settings and the watcher look again.
    private(set) var revision = 0

    init(api: FamilyAPI, files: FilesAPI, folder: InboxFolder, directory: URL, scans: FilesScanStatus,
         trash: @escaping @Sendable (URL) throws -> Void) {
        self.api = api
        self.files = files
        self.folder = folder
        self.scans = scans
        self.trash = trash
        sender = FilesTextSender(api: api, files: files)
        ledgerFile = directory.appending(path: "inbox.json")
        let request = api.knowledgeTags()
        tags = { await ScanKnowledge.serverTags(request) }
        names = LetterReview.familyNames(api)
    }

    /// Reads what the last run left, for the settings before the first run of this launch.
    func load() async {
        guard lastRun == nil, let ledger = await KnowledgeKept<ImportLedger>(ledgerFile).load() else { return }
        if lastRun == nil { lastRun = ledger.lastRun }
    }

    // MARK: The folder

    func choose(_ url: URL) async throws {
        try await folder.choose(url)
        await forgetLedger()
    }

    /// The folder isn't an inbox any more; its files stay.
    func remove() async {
        folder.forget()
        await forgetLedger()
    }

    private func forgetLedger() async {
        gate.bump()
        await KnowledgeKept<ImportLedger>(ledgerFile).save(nil)
        left = []
        lastRun = nil
        phase = .idle
        revision += 1
    }

    // MARK: Importing

    /// Imports what is in the folder. `asked`: *Import Now*, which also tries again what couldn't be
    /// imported and doesn't mind Low Data Mode; `reads`: the texts are read here right away (not in the
    /// background's few seconds: the next device that is open does it).
    func run(asked: Bool = false, reads: Bool = true) async -> FilesWorkEnd {
        let url: URL
        switch await folder.current() {
        case .none:
            phase = .idle
            return .done
        case .missing:
            phase = .failed(String(localized: "The inbox can’t be found any more. Choose it again."))
            return .done
        case let .chosen(found):
            url = found
        }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            try await folder.check(url)
        } catch {
            phase = .failed(error.localizedDescription)
            return .done
        }
        phase = .looking
        filing = nil
        let work = FolderImport(root: url, importer: importer(reads: reads), ledger: ledgerFile, interval: interval)
        await work.load()
        prepare(work, asked: asked)
        let generation = gate.current
        let end = await work.run(retry: asked)
        guard gate.current == generation else { return .later }
        ended(end, work: work)
        return end
    }

    private func importer(reads: Bool) -> FileImporter {
        let gate = gate, generation = gate.current, signOuts = signOuts
        var importer = FileImporter(api: files, source: .inbox, trash: trash)
        importer.isCurrent = { gate.current == generation && KnowledgeDiskGate.signOuts.current == signOuts }
        if reads {
            importer.read = { [weak self] file in await self?.read(file) ?? FileImporter.Reading() }
        }
        return importer
    }

    private func prepare(_ work: FolderImport, asked: Bool) {
        let downloads = downloads
        work.downloads = { asked && !downloads().allowed ? .unlimited : downloads() }
        work.mayUpload = { asked || !Connectivity.shared.isConstrained }
        work.progressed = { [weak self] left in self?.phase = left > 0 ? .importing(left: left) : .looking }
        work.taken = { [weak self] item, text in await self?.took(item, text) }
    }

    /// A file on its way: its text is read while it is still here, and the family's tags that suit it
    /// are found.
    private func read(_ file: KnowledgeLocalFile) async -> FileImporter.Reading {
        let name = KnowledgePath.parts(file.path).last ?? file.path
        let capture = await scans.capture(for: name)
        let text = KnowledgeText.canRead(file.url)
            ? await FilesReader.read(file.url, name: name, capture: capture) : nil
        return FileImporter.Reading(tags: await suggestedTags(name: name, text: text), text: text)
    }

    private func suggestedTags(name: String, text: FilesReadText?) async -> [String] {
        let known: (tags: [String], names: [String])
        if let filing {
            known = filing
        } else {
            known = (ScanFilingSettings().suggestable(await tags()), await names())
            filing = known
        }
        guard !known.tags.isEmpty else { return [] }
        return InboxSuggestion.tags(name: name, pages: text?.pages ?? [], known: known.tags, names: known.names)
    }

    /// On the server: its text follows. If that fails the file is read again later, from the server.
    private func took(_ item: FilesItem, _ text: FilesReadText?) async {
        imported += 1
        await trashed()
        if let text, let hash = item.hash {
            do {
                try await sender.send(text, for: item.id, hash: hash)
            } catch {
                KnowledgeFolder.log.error("Text not sent: \(error.localizedDescription, privacy: .public)")
            }
        }
        changed()
    }

    private func ended(_ end: FilesWorkEnd, work: FolderImport) {
        left = work.left(links: false)
        lastRun = work.ledger.lastRun
        phase = switch end {
        case .done, .later: .idle
        case let .outage(message), let .refused(message): .waiting(message)
        }
    }
}

/// How an imported file is filed: by what its text says, with what the family uses already.
enum InboxSuggestion {
    /// The start of a text says what it is about (and a long one takes its time).
    static let maxText = 20_000

    static func text(_ pages: [String]) -> String {
        String(pages.joined(separator: "\n").prefix(maxText))
    }

    /// Of the family's tags those that suit the file, by its name and the start of its text.
    static func tags(name: String, pages: [String], known: [String], names: [String]) -> [String] {
        let title = (name as NSString).deletingPathExtension.replacingOccurrences(of: "_", with: " ")
        return LetterHeuristic.suggest(title + "\n" + text(pages), names: names, known: known).tags
    }

    /// A name that says what the file is ("2026-11-13_Anna_Zeugnis.pdf"), from its text; nil when there
    /// is nothing better than the one it has.
    static func fileName(_ suggestion: LetterSuggestion, current: String, known: [String], names: [String]) -> String? {
        guard suggestion.title?.isEmpty == false, let date = suggestion.date else { return nil }
        let label = suggestion.person.map { person in
            NameMatch.tag(for: person, known: known, family: names) ?? NameMatch.firstNames([person]).first ?? person
        }
        let name = ScanFileName.sanitized(suggestion.fileName(today: date, label: label))
        let ext = (current as NSString).pathExtension
        let full = ext.isEmpty ? name : "\(name).\(ext)"
        return full == current ? nil : full
    }
}
