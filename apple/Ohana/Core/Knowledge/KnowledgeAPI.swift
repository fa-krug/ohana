import Foundation

// The knowledge base's routes the app's indexer uses (server/lib/knowledge/routes.ts; editors
// only, a viewer gets 404): the family's folder, the manifest of what this device sees in it and
// the text of the files the server asks for. Paths are relative to the folder, NFC, "/"-separated.

/// What the server takes (server/lib/knowledge/input.ts, manifest.ts, documents.ts): above it a
/// request is refused (400, 413), so the app keeps below.
nonisolated enum KnowledgeLimits {
    static let maxFiles = 20_000
    static let maxPages = 2000
    /// The text of an upload, in UTF-8 bytes.
    static let maxTextBytes = 2_000_000
    static let maxPathLength = 1024
    static let maxTags = 50
    static let maxTagLength = 100
    static let maxDeviceLength = 100
    /// Files larger than this aren't read (a video, a disk image): no paperwork.
    static let maxFileSize: Int64 = 100_000_000
}

/// The family's knowledge folder on the server (GET/POST /knowledge/folder).
nonisolated struct KnowledgeFolderInfo: Codable, Equatable, Sendable {
    var id: String
    var createdAt: String
    /// The last manifest any device sent, and the name of that device; nil before one.
    var lastManifestAt: String?
    var lastManifestDevice: String?
    /// Difficult scans go to the family's AI as images (the family's setting); nil from a server
    /// from before it.
    var aiScans: Bool?
}

nonisolated struct KnowledgeFolderResponse: Codable, OffMainDecodable {
    var folder: KnowledgeFolderInfo?
}

/// GET /knowledge/status: the folder, the family's documents by status and the number of chunks
/// (Settings → Knowledge). Without a folder every count is 0.
nonisolated struct KnowledgeStatusInfo: Codable, Equatable, OffMainDecodable {
    nonisolated struct Counts: Codable, Equatable, Sendable {
        var pending = 0
        var ready = 0
        var failed = 0
        var missing = 0
        var excluded = 0
    }

    /// The cards of the family's ready documents.
    nonisolated struct CardCounts: Codable, Equatable, Sendable {
        var ready = 0
        /// Of `ready`: made before cards had keywords.
        var outdated = 0
        var pending = 0
        /// Of `pending`: written again, still showing the earlier card.
        var rewriting = 0
        var failed = 0
    }

    var folder: KnowledgeFolderInfo?
    var counts: Counts
    var chunks: Int
    /// Cards are made (the family's AI is set up); nil from a server from before them.
    var cards: Bool?
    /// The cards by status; nil from a server from before card counts.
    var cardCounts: CardCounts?
    /// Page images can be transcribed by the family's AI (set up, the assistant on); nil from a
    /// server from before page scans.
    var scans: Bool?
    /// The switch of a server from before the family's consent (`aiConsent`); nothing any more.
    var aiScans: Bool?
    /// Whether an editor allowed the documents to go to the family's AI provider; nil from an older server.
    var aiConsent: KnowledgeAIConsent?
    /// Documents the server's worker still has to finish (read, pages transcribed, summary
    /// written); nil from a server from before it (which also needs *Read All* to ask for the
    /// summaries at its end).
    var working: Int?
    /// The family's files on the server; nil from an older one.
    var files: Files?
    /// The server's own backup; nil from an older one.
    var backup: Backup?

    nonisolated struct Files: Codable, Equatable, Sendable {
        var count = 0
        var bytes: Int64 = 0
        var trashed = 0
        /// No device has read their text yet.
        var unread = 0
        /// Brought by an inbox, not looked at yet.
        var new = 0
    }

    /// The backup to S3-compatible storage.
    nonisolated struct Backup: Codable, Equatable, Sendable {
        var configured = false
        /// When the files' last went through.
        var lastAt: String?
        /// When the newest copy of the database went up: the files' names and tags are in it.
        var databaseAt: String?
        /// Files that wait for it.
        var pending: Int?
        /// What is wrong, as an English sentence; nil once all is well.
        var error: String?
        /// The same as a code (`text(in:)`); nil from an older server.
        var problem: KnowledgeBackupProblem?
    }
}

/// What is wrong with the server's backup. The codes are the server's
/// (`server/lib/maintenance/s3/problem.ts`); each has its numbers.
nonisolated struct KnowledgeBackupProblem: Codable, Equatable, Sendable {
    var code: String
    var status: Int?
    var files: Int?
    var documents: Int?
    var photos: Int?
    var unmounted: Bool?
    /// `wrong_region`: the bucket's region, when the storage says it.
    var region: String?
}

/// POST /knowledge/cards: how many cards wait for the worker now, and the counts.
nonisolated struct KnowledgeCardsRewritten: Codable, OffMainDecodable {
    var queued: Int
    var cardCounts: KnowledgeStatusInfo.CardCounts
}

/// The family's consent to its documents going to the AI provider: given by an editor, for `host` alone.
nonisolated struct KnowledgeAIConsent: Codable, Equatable, Sendable {
    /// The AI is set up and the assistant on, but nobody allowed it yet.
    var needed: Bool
    var allowed: Bool
    var host: String?

    /// How the server says that nobody allowed it (server/lib/knowledge/consent.ts `DOCUMENTS_NOT_ALLOWED`).
    private static let refusal = "No editor has allowed the family's AI"

    /// The server's `message`, in the user's language when it is that one.
    static func text(_ message: String) -> String {
        guard message.hasPrefix(refusal) else { return message }
        return String(localized: "An editor has to allow the documents to go to the AI first (Settings → Knowledge).")
    }
}

/// What the indexer reads of GET /knowledge/status: whether page images may go to the family's AI.
nonisolated struct KnowledgeScanStatus: OffMainDecodable {
    /// The family's AI can read them; nil from a server from before page scans.
    var scans: Bool?
    var aiConsent: KnowledgeAIConsent?

    /// Every page of a PDF or image goes to the family's AI once it can read them and an editor allowed
    /// it; never to a server from before that was asked.
    var capture: KnowledgeText.ScanCapture { scans == true && aiConsent?.allowed == true ? .all : .none }

    /// A server from before the consent that wants the pages: it asks again and again for files whose
    /// pages didn't come, though they never will.
    var wantsWithoutConsent: Bool { scans == true && aiConsent == nil }
}

extension KnowledgeStatusInfo {
    /// The family's AI reads page images (every page goes to it by itself; *Read Again with the Assistant*).
    var readsScans: Bool { KnowledgeScanStatus(scans: scans, aiConsent: aiConsent).capture == .all }
}

/// GET /knowledge/tags: the family's tags, the most used first: those of its documents, and those added
/// in the settings before any file has them (`count` 0).
nonisolated struct KnowledgeTagsResponse: Codable, Equatable, OffMainDecodable {
    nonisolated struct Tag: Codable, Equatable, Sendable {
        var tag: String
        var count: Int
        /// The family's color for it (Finder and Files show it); nil: none, or one this version doesn't know.
        var color: TagColor?

        init(tag: String, count: Int, color: TagColor? = nil) {
            self.tag = tag
            self.count = count
            self.color = color
        }
    }

    var tags: [Tag]
}

/// A tag as the server sends it: a color this version doesn't know is none.
nonisolated extension KnowledgeTagsResponse.Tag {
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: KnowledgeTagKeys.self)
        let color = (try? values.decodeIfPresent(String.self, forKey: .color)) ?? nil
        self.init(
            tag: try values.decode(String.self, forKey: .tag),
            count: try values.decode(Int.self, forKey: .count),
            color: color.flatMap(TagColor.init(rawValue:)))
    }
}

nonisolated private enum KnowledgeTagKeys: String, CodingKey { case tag, count, color }

/// POST /knowledge/tags/color: `color` null takes it off.
nonisolated struct KnowledgeTagColorBody: Encodable, Sendable {
    var tag: String
    var color: TagColor?

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(tag, forKey: .tag)
        try container.encode(color, forKey: .color)
    }

    private enum CodingKeys: String, CodingKey { case tag, color }
}

/// POST /knowledge/tags, …/rename, …/remove and …/color: the family's tags afterwards, how many of the server's files
/// changed (none for a tag added), and how many in a folder linked on a device keep the old tag (their
/// Finder tags are the device's: the server can't change them).
nonisolated struct KnowledgeTagsChange: Decodable, Equatable, OffMainDecodable {
    var tags: [KnowledgeTagsResponse.Tag]
    var changed: Int
    var kept: Int

    private enum CodingKeys: String, CodingKey { case tags, changed, kept }

    init(tags: [KnowledgeTagsResponse.Tag], changed: Int = 0, kept: Int = 0) {
        self.tags = tags
        self.changed = changed
        self.kept = kept
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tags = try container.decode([KnowledgeTagsResponse.Tag].self, forKey: .tags)
        changed = (try? container.decodeIfPresent(Int.self, forKey: .changed)) ?? 0
        kept = (try? container.decodeIfPresent(Int.self, forKey: .kept)) ?? 0
    }
}

/// One file of a manifest, and what an upload says of its file.
nonisolated struct KnowledgeFileInfo: Codable, Equatable, Sendable {
    var path: String
    var size: Int64
    /// Its modification date, in ms since 1970.
    var mtime: Int64
    /// SHA-256, lowercase hex.
    var hash: String
    var tags: [String]
}

/// One file of a manifest. `hash` nil (sent as JSON null): the file is there, but this run couldn't
/// hash it (iCloud didn't load it, or it waits for a better connection) and there's no hash of it
/// on the device: the server keeps its document as it is and doesn't ask for it.
nonisolated struct KnowledgeManifestFile: Encodable, Equatable, Sendable {
    var path: String
    var size: Int64
    var mtime: Int64
    var hash: String?
    var tags: [String]
    /// The version of the reader this device reads the file with (`KnowledgeText.reader(forPath:)`):
    /// the server asks again for a document read by an older one.
    var reader = 1

    private enum CodingKeys: String, CodingKey { case path, size, mtime, hash, tags, reader }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(path, forKey: .path)
        try c.encode(size, forKey: .size)
        try c.encode(mtime, forKey: .mtime)
        // Explicitly null, not left out.
        try c.encode(hash, forKey: .hash)
        try c.encode(tags, forKey: .tags)
        try c.encode(reader, forKey: .reader)
    }
}

/// POST /knowledge/manifest: every file this device sees in the folder.
nonisolated struct KnowledgeManifestBody: Encodable, Sendable {
    var folderId: String
    var files: [KnowledgeManifestFile]
    /// The device's name, shown with the folder's last manifest.
    var device: String?
}

nonisolated struct KnowledgeManifestAnswer: OffMainDecodable {
    /// The paths whose text the server wants.
    var upload: [String]
}

/// PUT /knowledge/documents: a file's text, page by page.
nonisolated struct KnowledgeUploadBody: Encodable, Sendable {
    var folderId: String
    var file: KnowledgeFileInfo
    var pages: [String]
    /// The reader version the text was read with.
    var reader = 1
    /// The user asked for the file to be read again: the server takes new text even from the same
    /// reader.
    var reread = false
    /// The file was read with its pages sent to the family's AI (`ScanCapture.all`): the server's
    /// manifest stops asking for it again.
    var scansChecked = false

    private enum CodingKeys: String, CodingKey {
        case folderId, path, hash, size, mtime, tags, pages, reader, reread, scansChecked
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(folderId, forKey: .folderId)
        try c.encode(file.path, forKey: .path)
        try c.encode(file.hash, forKey: .hash)
        try c.encode(file.size, forKey: .size)
        try c.encode(file.mtime, forKey: .mtime)
        try c.encode(file.tags, forKey: .tags)
        try c.encode(pages, forKey: .pages)
        try c.encode(reader, forKey: .reader)
        if reread { try c.encode(true, forKey: .reread) }
        if scansChecked { try c.encode(true, forKey: .scansChecked) }
    }
}

/// PUT /knowledge/documents answers 202 `{id, status}` (an older server may answer less).
nonisolated struct KnowledgeUploadAnswer: Decodable, Sendable {
    var id: String?
    var status: String?
}

extension FamilyAPI {
    /// The family's folder; nil before a device chose one.
    func knowledgeFolder() async throws -> KnowledgeFolderInfo? {
        let response: KnowledgeFolderResponse = try await get("/knowledge/folder")
        return response.folder
    }

    /// The family's folder, made by this call when there's none yet.
    func createKnowledgeFolder() async throws -> KnowledgeFolderInfo {
        let response: KnowledgeFolderResponse = try await send(.post, "/knowledge/folder", body: [String: String]())
        guard let folder = response.folder else { throw APIError.decoding("folder") }
        return folder
    }

    /// Replaces the family's folder (deleting its documents) by a new one, with a new id: another
    /// folder was chosen anyway (`KnowledgeLinkDecision.replace`).
    func replaceKnowledgeFolder() async throws -> KnowledgeFolderInfo {
        let response: KnowledgeFolderResponse = try await send(.post, "/knowledge/folder", body: ["replace": true])
        guard let folder = response.folder else { throw APIError.decoding("folder") }
        return folder
    }

    /// The folder and what's in the index, kept on the device (Settings → Knowledge).
    func knowledgeStatus() -> CachedGet<KnowledgeStatusInfo> {
        cached("/knowledge/status")
    }

    /// The family's tags (those no file has yet too), kept on the device (a scan's suggestions).
    func knowledgeTags() -> CachedGet<KnowledgeTagsResponse> {
        cached("/knowledge/tags")
    }

    /// Adds a tag to the family's before any file has it (one there is: the list as it is).
    func addKnowledgeTag(_ tag: String) async throws -> KnowledgeTagsChange {
        try await changeKnowledgeTags("/knowledge/tags", ["tag": tag])
    }

    /// Renames a tag on every file of the family that has it (onto one there is: the two become one).
    func renameKnowledgeTag(_ tag: String, to newName: String) async throws -> KnowledgeTagsChange {
        try await changeKnowledgeTags("/knowledge/tags/rename", ["from": tag, "to": newName])
    }

    /// Takes a tag off every file of the family that has it.
    func removeKnowledgeTag(_ tag: String) async throws -> KnowledgeTagsChange {
        try await changeKnowledgeTags("/knowledge/tags/remove", ["tag": tag])
    }

    /// Gives a tag its color (nil: none); the server tells Finder and Files.
    func colorKnowledgeTag(_ tag: String, _ color: TagColor?) async throws -> KnowledgeTagsChange {
        try await changeKnowledgeTags("/knowledge/tags/color", KnowledgeTagColorBody(tag: tag, color: color))
    }

    /// The change, its tags kept on the device as `knowledgeTags()`'s copy.
    private func changeKnowledgeTags(
        _ path: String, _ body: some Encodable & Sendable
    ) async throws -> KnowledgeTagsChange {
        let answer: KnowledgeTagsChange = try await send(.post, path, body: body)
        let get = knowledgeTags()
        if let data = try? APIClient.encoder.encode(KnowledgeTagsResponse(tags: answer.tags)) {
            get.client.cache?.write(data, for: get.key)
        }
        return answer
    }

    /// Sends the manifest; the paths the server wants the text of. The body (up to 20 000 files)
    /// is encoded off the main thread.
    func sendKnowledgeManifest(_ body: KnowledgeManifestBody) async throws -> [String] {
        let encoded = try await KnowledgeJSON.encode(body)
        let (data, _) = try await client.data(for: client.request(.post, path("/knowledge/manifest"), body: encoded))
        return try await client.decode(KnowledgeManifestAnswer.self, from: data).upload
    }

    /// Uploads a file's text (202: the server's worker indexes it); its JSON (up to 2 MB of text)
    /// is made off the main thread. The document's id, when the server says it.
    @discardableResult
    func uploadKnowledgeDocument(_ body: KnowledgeUploadBody) async throws -> String? {
        let encoded = try await KnowledgeJSON.encode(body)
        let (data, _) = try await client.data(for: client.request(.put, path("/knowledge/documents"), body: encoded))
        return (try? JSONDecoder().decode(KnowledgeUploadAnswer.self, from: data))?.id
    }

    /// Sends a page's image for the family's AI to transcribe (202); `hash` is the document's, so
    /// a page of an older version is refused (409). `force`: an editor asked (*Read Again with the
    /// Assistant*), so the family's setting doesn't matter.
    func sendKnowledgePageScan(documentID: String, page: Int, hash: String, jpeg: Data, force: Bool) async throws {
        var query: [String: String?] = ["hash": hash]
        if force { query["force"] = "1" }
        let request = client.request(.put, path("/knowledge/documents/\(documentID)/pages/\(page)/scan"), query: query,
                                     body: jpeg, contentType: "image/jpeg")
        _ = try await client.data(for: request)
    }

    /// Has the server write the family's cards again (POST /knowledge/cards, 202): those made before
    /// keywords and the failed ones, or `all`. Each keeps showing until its new one is written.
    @discardableResult
    func rewriteKnowledgeCards(all: Bool) async throws -> KnowledgeCardsRewritten {
        try await send(.post, "/knowledge/cards", body: ["all": all])
    }

    /// Allows the family's documents to go to the AI provider at `host`, or takes that back (editors; 409
    /// when the provider changed meanwhile).
    @discardableResult
    func setDocumentsAllowed(_ allowed: Bool, host: String?) async throws -> AssistantSettings {
        struct Body: Encodable { let allowed: Bool; let host: String? }
        return try await send(.put, "/ai/documents", body: Body(allowed: allowed, host: host))
    }
}

extension FamilyAPI {
    /// The linked folder `folderID` moved to the server as far as it can: documents whose file was gone
    /// from it before go.
    func finishFolderMove(folderID: String) async throws {
        try await perform(.post, "/knowledge/files/folder-moved", body: ["folderId": folderID])
    }
}

/// The indexer's big request bodies, encoded off the main thread (as `APIClient.encoder` would).
nonisolated enum KnowledgeJSON {
    @concurrent
    static func encode(_ body: some Encodable & Sendable) async throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return try encoder.encode(body)
    }
}

/// The device's name as the manifest sends it and the server keeps it: NFC, trimmed, at most
/// `maxDeviceLength` UTF-16 units (cut at a character); nil when blank.
nonisolated enum KnowledgeDevice {
    static func normalized(_ name: String?) -> String? {
        guard let name else { return nil }
        var result = name.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.utf16.count > KnowledgeLimits.maxDeviceLength {
            var cut = ""
            var length = 0
            for character in result {
                let units = character.utf16.count
                guard length + units <= KnowledgeLimits.maxDeviceLength else { break }
                cut.append(character)
                length += units
            }
            result = cut.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return result.isEmpty ? nil : result
    }

    /// Whether the server's `device` names this device (`own`), both compared normalized.
    static func isThisDevice(_ device: String?, own: String) -> Bool {
        guard let device = normalized(device) else { return false }
        return device == normalized(own)
    }
}

extension ServerInfo {
    /// The server has the knowledge base on (a server from before it doesn't list it).
    var hasKnowledge: Bool { modules.contains("knowledge") }
}
