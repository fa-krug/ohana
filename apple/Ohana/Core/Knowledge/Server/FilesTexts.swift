import Foundation

// The text of the family's files: the server keeps the files, a device reads them (PDFKit, Vision)
// and sends the text, page by page, and, wherever the family set up its AI, every page of PDFs and
// images as a picture for it.

/// A file's text as this device read it.
nonisolated struct FilesReadText: Equatable, Sendable {
    var pages: [String]
    /// The pages' pictures for the family's AI (`KnowledgeText.ScanCapture.all`).
    var scans: [KnowledgeText.PageScan] = []
    /// `KnowledgeText.reader(forPath:)`.
    var reader: Int
    /// It was read with the pictures wanted (a file may have none): the server asks no more.
    var checkedScans = false
    /// The pages are only its name, folders and tags, until a device that reads it sends its text.
    var byName = false
}

/// How a piece of work on the family's files ended.
nonisolated enum FilesWorkEnd: Equatable, Sendable {
    case done
    /// No connection, the server down or full: tried again with the uploads' backoff.
    case outage(String)
    /// Signed out, or no longer an editor.
    case refused(String)
    /// Cancelled, or something more urgent waits: the rest comes later.
    case later

    init(_ error: any Error) {
        switch error {
        case is CancellationError:
            self = .later
        case FilesError.unauthorized, FilesError.forbidden:
            self = .refused(error.localizedDescription)
        default:
            self = .outage(error.localizedDescription)
        }
    }

    /// Worth trying again by itself.
    static func isTemporary(_ error: any Error) -> Bool {
        if let error = error as? FilesError { return error.isTemporary }
        return false
    }
}

/// Whether the server's AI takes page pictures (GET /knowledge/status), asked at most every few minutes.
final class FilesScanStatus {
    static var age: TimeInterval = 5 * 60

    private let api: FamilyAPI
    private var known: (status: KnowledgeScanStatus, date: Date)?

    init(api: FamilyAPI) {
        self.api = api
    }

    /// Which pages' pictures to keep while reading the file called `name`: all of a PDF or image wherever
    /// the family's AI reads them; `forced`: asked anew (*Read Again with the Assistant*).
    func capture(for name: String, forced: Bool = false) async -> KnowledgeText.ScanCapture {
        guard KnowledgeText.reader(forPath: name) > 1, let status = await status(fresh: forced) else { return .none }
        return status.capture
    }

    private func status(fresh: Bool) async -> KnowledgeScanStatus? {
        if !fresh, let known, Date().timeIntervalSince(known.date) < Self.age { return known.status }
        guard var status: KnowledgeScanStatus = try? await api.get("/knowledge/status") else { return nil }
        await status.turnOn(api)
        known = (status, Date())
        return status
    }
}

extension KnowledgeScanStatus {
    /// Every page of a PDF or image goes to the family's AI wherever it reads them: there is no switch.
    var capture: KnowledgeText.ScanCapture { scans == true ? .all : .none }

    /// A server from before the family's AI always read the knowledge base still has its switch
    /// (`aiScans`, off at first, and then it refuses the pictures and writes no summaries): an editor's
    /// device turns it on as soon as it sees it off.
    @MainActor
    mutating func turnOn(_ api: FamilyAPI) async {
        guard scans == true, aiScans == false else { return }
        do {
            let folder = try await api.setKnowledgeAIScans(true)
            aiScans = folder?.aiScans ?? true
        } catch {
            let message = error.localizedDescription
            KnowledgeFolder.log.info("The assistant's reading not turned on: \(message, privacy: .public)")
        }
    }
}

/// Sends a file's text to the server.
struct FilesTextSender {
    let api: FamilyAPI
    let files: FilesAPI

    /// Sends `text` of the file `id` with the contents `hash`, then its pages' pictures. Only once they
    /// are all there does the server hear that it needn't ask for them again, so an outage in between
    /// costs nothing: the file is read again. `again`: the user asked (*Read Again*); `forced`: the
    /// pictures whatever an older server's switch says. False when the server didn't want the pictures.
    @discardableResult
    func send(_ text: FilesReadText, for id: String, hash: String, again: Bool = false,
              forced: Bool = false) async throws -> Bool {
        let inSteps = !text.scans.isEmpty && !again
        var upload = FilesTextUpload(hash: hash, reader: text.reader, pages: text.pages)
        upload.reread = again ? true : nil
        upload.scansChecked = text.checkedScans && !inSteps ? true : nil
        upload.byName = text.byName ? true : nil
        let document = try await files.uploadText(upload, for: id)
        for scan in text.scans {
            do {
                try await api.sendKnowledgePageScan(documentID: document.id, page: scan.page, hash: hash,
                                                    jpeg: scan.jpeg, force: forced)
            } catch {
                if error is CancellationError || APIError.isTemporary(error) { throw error }
                KnowledgeFolder.log.info("Page picture refused: \(error.localizedDescription, privacy: .public)")
                return false
            }
        }
        if inSteps {
            upload.scansChecked = true
            try await files.uploadText(upload, for: id)
        }
        return true
    }
}

/// Something the device keeps for a family in a file of its own (JSON), written off the main actor and
/// never again once the account signed out.
nonisolated struct KnowledgeKept<Value: Codable & Sendable>: Sendable {
    let file: URL
    private let signOuts = KnowledgeDiskGate.signOuts.current

    init(_ file: URL) {
        self.file = file
    }

    @concurrent
    func load() async -> Value? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(Value.self, from: data)
    }

    /// Writes `value`, or removes the file for nil.
    @concurrent
    func save(_ value: Value?) async {
        KnowledgeDiskGate.signOuts.run(at: signOuts) {
            do {
                guard let value else {
                    try? FileManager.default.removeItem(at: file)
                    return
                }
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                try JSONEncoder().encode(value).write(to: file, options: .atomic)
            } catch {
                KnowledgeFolder.log.error("Not kept: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
