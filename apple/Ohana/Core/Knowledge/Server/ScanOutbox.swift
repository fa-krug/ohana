import Foundation
import Observation

/// A scan on its way to the family's files: kept on the device as a folder with the PDF and this, until
/// the server has both the file and its text.
nonisolated struct OutboxScan: Codable, Equatable, Identifiable, Sendable {
    var id = UUID().uuidString
    /// With ".pdf".
    var name: String
    var tags: [String]
    /// `ScanToSend.peopleChosen`; nil: kept by an older version.
    var peopleChosen: Bool?
    var hash: String
    /// In ms since 1970.
    var mtime: Int64
    /// The text as it was read while scanning, page by page.
    var pages: [String]
    /// Its file on the server, once it's there.
    var nodeID: String?
    /// The server refused it: it stays, and is tried again when the user asks.
    var error: String?
}

/// Letters and receipts for the family's files (`ScanFiling`): written to the device first, then sent,
/// so a scan is never lost: the sheet can close, the app can quit, the connection can be gone. They are
/// kept apart from what signing out removes, per server and family: one that couldn't be sent before
/// goes once an editor of the family is signed in again.
@Observable
final class ScanOutbox {
    private(set) var waiting: [OutboxScan] = []
    private(set) var sending = false
    /// Why the last attempt to send ended early (no connection, the server down or full).
    private(set) var outage: String?

    let files: FilesAPI
    private let directory: URL
    /// A scan reached the server.
    @ObservationIgnored var sent: () -> Void = {}
    @ObservationIgnored private let signOuts = KnowledgeDiskGate.signOuts.current
    @ObservationIgnored private var loaded = false

    init(files: FilesAPI, directory: URL) {
        self.files = files
        self.directory = directory
    }

    static func directory(for location: KnowledgeLocation) -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support.appending(path: "Ohana/Scans/\(location.serverKey)", directoryHint: .isDirectory)
            .appending(path: KnowledgeLocation.safe(location.familyID), directoryHint: .isDirectory)
    }

    /// Scans the server refused.
    var refused: [OutboxScan] { waiting.filter { $0.error != nil } }

    func load() async {
        guard !loaded else { return }
        let found = await Self.list(directory)
        guard !loaded else { return }
        loaded = true
        waiting = found + waiting.filter { scan in !found.contains { $0.id == scan.id } }
    }

    /// Keeps the PDF on the device; `flush` sends it. Throws when it can't be written.
    func add(_ new: ScanToSend) async throws {
        // Later than the one before, also within a millisecond: that is the order they're sent in.
        let earliest = waiting.map(\.mtime).max().map { $0 + 1 } ?? 0
        let scan = try await Self.keep(new, in: directory, notBefore: earliest)
        if !waiting.contains(where: { $0.id == scan.id }) { waiting.append(scan) }
    }

    /// Sends what waits, oldest first. `retry`: also what the server refused before.
    func flush(retry: Bool = false) async -> FilesWorkEnd {
        await load()
        guard !sending, signOuts == KnowledgeDiskGate.signOuts.current else { return .done }
        sending = true
        outage = nil
        defer { sending = false }
        var tried = Set<String>()
        while let scan = waiting.first(where: { !tried.contains($0.id) && (retry || $0.error == nil) }) {
            tried.insert(scan.id)
            do {
                try await send(scan)
                waiting.removeAll { $0.id == scan.id }
                await Self.remove(scan, in: directory)
                sent()
            } catch {
                guard Self.isRefusal(error) else {
                    let end = FilesWorkEnd(error)
                    if case let .outage(message) = end { outage = message }
                    return end
                }
                var refused = waiting.first { $0.id == scan.id } ?? scan
                refused.error = error.localizedDescription
                await keep(refused)
            }
            if signOuts != KnowledgeDiskGate.signOuts.current { return .later }
        }
        return .done
    }

    /// The server answered and won't take the file; anything else is tried again.
    private static func isRefusal(_ error: any Error) -> Bool {
        guard let error = error as? FilesError, !error.isTemporary else { return false }
        if case .forbidden = error { return false }
        return error != .unauthorized
    }

    /// The file, then its text. After an interruption in between the file is found by its contents.
    private func send(_ scan: OutboxScan) async throws {
        var nodeID = scan.nodeID
        if nodeID == nil {
            let file = Self.folder(of: scan, in: directory).appending(path: Self.fileName)
            var upload = FilesUpload(name: scan.name, hash: scan.hash, mtime: scan.mtime)
            // A member's name among them (whose letter it is) makes them its person.
            upload.setFinderTags(KnowledgeTags.cleaned(scan.tags))
            upload.peopleEdited = scan.peopleChosen ?? false
            upload.ifNew = true
            upload.rename = true
            let item = try await files.upload(file, as: upload).item
            nodeID = item.id
            var known = scan
            known.nodeID = item.id
            known.error = nil
            await keep(known)
        }
        // Without any text a device reads the file itself.
        guard let nodeID, scan.pages.contains(where: { !$0.isEmpty }) else { return }
        do {
            let text = FilesTextUpload(hash: scan.hash, reader: KnowledgeText.readerVersion,
                                       pages: KnowledgeText.limited(scan.pages))
            try await files.uploadText(text, for: nodeID)
        } catch {
            // Changed or deleted on the server meanwhile: the file is there, that's what counts.
            guard !Self.isRefusal(error) else { return }
            throw error
        }
    }

    private func keep(_ scan: OutboxScan) async {
        if let index = waiting.firstIndex(where: { $0.id == scan.id }) { waiting[index] = scan }
        await Self.save(scan, in: directory)
    }

    // MARK: On the disk

    nonisolated private static let fileName = "scan.pdf"
    nonisolated private static let infoName = "scan.json"

    nonisolated private static func folder(of scan: OutboxScan, in directory: URL) -> URL {
        directory.appending(path: scan.id, directoryHint: .isDirectory)
    }

    /// Written beside its place, then moved there: a scan in the folder is whole.
    @concurrent
    nonisolated private static func keep(_ new: ScanToSend, in directory: URL,
                                         notBefore earliest: Int64) async throws -> OutboxScan {
        let manager = FileManager.default
        let temporary = directory.appending(path: ".\(UUID().uuidString)", directoryHint: .isDirectory)
        try manager.createDirectory(at: temporary, withIntermediateDirectories: true)
        do {
            let file = temporary.appending(path: fileName)
            try new.pdf.write(to: file)
            let scan = OutboxScan(name: new.name, tags: new.tags, peopleChosen: new.peopleChosen,
                                  hash: try FilesHash.sha256(of: file).hash,
                                  mtime: max(FilesDate.milliseconds(Date()), earliest), pages: new.pages)
            try JSONEncoder().encode(scan).write(to: temporary.appending(path: infoName))
            try manager.moveItem(at: temporary, to: folder(of: scan, in: directory))
            return scan
        } catch {
            try? manager.removeItem(at: temporary)
            throw error
        }
    }

    @concurrent
    nonisolated private static func save(_ scan: OutboxScan, in directory: URL) async {
        let file = folder(of: scan, in: directory).appending(path: infoName)
        try? JSONEncoder().encode(scan).write(to: file, options: .atomic)
    }

    @concurrent
    nonisolated private static func remove(_ scan: OutboxScan, in directory: URL) async {
        try? FileManager.default.removeItem(at: folder(of: scan, in: directory))
    }

    @concurrent
    nonisolated private static func list(_ directory: URL) async -> [OutboxScan] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                                    options: .skipsHiddenFiles)) ?? []
        return folders.compactMap { folder in
            guard let data = try? Data(contentsOf: folder.appending(path: infoName)) else { return nil }
            return try? JSONDecoder().decode(OutboxScan.self, from: data)
        }
        .sorted { $0.mtime < $1.mtime }
    }
}
