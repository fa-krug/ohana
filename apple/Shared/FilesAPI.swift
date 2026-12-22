import Foundation

// The family's files on the server (docs/plan.md, phase 14; server/lib/knowledge/files/): files,
// all in one root and told apart by tags, under /api/v1/families/{id}/knowledge/files. Compiled into the app
// and its extensions
// (the File Provider extension is its main user): Foundation only, no app code, nothing on the
// main actor.

/// `{item}`.
nonisolated struct FilesItemAnswer: Decodable, Sendable {
    var item: FilesItem?
}

/// The client of the family's files. A value: make one where it's needed. Contents go from and to
/// files on disk, never through memory; `progress` gets the transfer as a child. Cancelling the
/// task cancels the request (`CancellationError`). Every other failure is a `FilesError`.
nonisolated struct FilesAPI: Sendable {
    /// Works as the id of the family's root, which holds every file.
    static let root = "root"
    /// The server takes files up to this size (blobs.ts `MAX_FILE_BYTES`).
    static let maxFileSize: Int64 = 100 * 1024 * 1024
    /// … and names up to this length, in UTF-8 (names.ts `MAX_NAME_BYTES`).
    static let maxNameBytes = 255
    /// How long the server may take to answer a question about metadata, in seconds.
    static let metadataTimeout: TimeInterval = 20
    /// How long a transfer may stand still.
    static let transferTimeout: TimeInterval = 60

    let server: URL
    let familyID: String
    private let token: String?
    private let session: URLSession

    /// No cache and no cookies on disk: the files are private.
    static let defaultSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForResource = 3600
        return URLSession(configuration: configuration)
    }()

    init(server: URL, token: String?, familyID: String, session: URLSession = FilesAPI.defaultSession) {
        self.server = server
        self.token = token
        self.familyID = familyID
        self.session = session
    }

    // MARK: Looking

    func item(_ id: String) async throws -> FilesItem {
        try await itemAnswer("GET", "/items/\(Self.segment(id))")
    }

    func children(of id: String, cursor: String? = nil, limit: Int? = nil) async throws -> FilesPage {
        try await json(
            "GET", "/items/\(Self.segment(id))/children",
            query: [("cursor", cursor), ("limit", limit.map(String.init))])
    }

    /// The file called `name`, compared as the server does (NFC, case ignored); not one in the trash.
    func child(named name: String) async throws -> FilesItem? {
        let key = Self.nameKey(name)
        var cursor: String?
        repeat {
            let page = try await children(of: Self.root, cursor: cursor)
            if let found = page.items.first(where: { Self.nameKey($0.name) == key }) { return found }
            cursor = page.items.isEmpty ? nil : page.nextCursor
        } while cursor != nil
        return nil
    }

    static func nameKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased().replacingOccurrences(of: "ς", with: "σ")
            .precomposedStringWithCanonicalMapping
    }

    /// Where `changes` start from, as of now.
    func anchor() async throws -> String {
        struct Answer: Decodable { var anchor: String }
        let answer: Answer = try await json("GET", "/anchor")
        return answer.anchor
    }

    /// `FilesError.expired` for an anchor the server can't continue from.
    func changes(since anchor: String, limit: Int? = nil) async throws -> FilesChanges {
        try await json("GET", "/changes", query: [("since", anchor), ("limit", limit.map(String.init))])
    }

    /// What is in the trash.
    func trashed(cursor: String? = nil, limit: Int? = nil) async throws -> FilesPage {
        try await json("GET", "/trash", query: [("cursor", cursor), ("limit", limit.map(String.init))])
    }

    /// The file with these contents, if the family has it: then its bytes needn't be sent.
    func lookup(hash: String) async throws -> FilesItem? {
        do {
            return try await itemAnswer("GET", "/lookup", query: [("hash", hash)])
        } catch FilesError.notFound {
            return nil
        }
    }

    /// Files whose text no device has read yet, or only a reader older than `reader`.
    /// `reads`: the extensions this device reads that another may not, so files whose text is only their
    /// name (an iPhone and a Word file) come to it again.
    func unread(reader: Int, reads: [String] = [], cursor: String? = nil, limit: Int? = nil) async throws -> FilesPage {
        try await json(
            "GET", "/unread",
            query: [("reader", String(reader)), ("reads", reads.isEmpty ? nil : reads.joined(separator: ",")),
                    ("cursor", cursor), ("limit", limit.map(String.init))]
        )
    }

    /// The contents a file has, and those of the last 30 days.
    func history(of id: String) async throws -> FilesHistory {
        try await json("GET", "/items/\(Self.segment(id))/versions")
    }

    // MARK: Requests

    /// A family route's JSON (`sub` from the family on, "/search"): for what isn't under
    /// /knowledge/files but belongs with it.
    func family<T: Decodable & Sendable>(_ sub: String, query: [(String, String?)] = []) async throws -> T {
        try Self.decode(await data(for: request("GET", "", base: sub, query: query)))
    }

    private func json<T: Decodable & Sendable>(
        _ method: String, _ sub: String, query: [(String, String?)] = [],
        body: Data? = nil,
        timeout: TimeInterval = FilesAPI.metadataTimeout
    ) async throws -> T {
        try Self.decode(await data(for: request(method, sub, query: query, body: body, timeout: timeout)))
    }

    private func itemAnswer(
        _ method: String, _ sub: String, query: [(String, String?)] = [],
        body: Data? = nil
    ) async throws -> FilesItem {
        try Self.item(await json(method, sub, query: query, body: body))
    }

    private static func item(_ answer: FilesItemAnswer) throws -> FilesItem {
        guard let item = answer.item else { throw FilesError.unreadable("item") }
        return item
    }

    private static func decode<T: Decodable>(_ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw FilesError.unreadable(String(describing: error))
        }
    }

    /// An id as one part of a path.
    private static func segment(_ id: String) -> String {
        id.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_.~"))) ?? id
    }

    func request(
        _ method: String, _ sub: String, base: String = "/knowledge/files", query: [(String, String?)] = [],
        body: Data? = nil, timeout: TimeInterval = FilesAPI.metadataTimeout
    ) -> URLRequest {
        var components = URLComponents(url: server, resolvingAgainstBaseURL: false) ?? URLComponents()
        var path = components.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        components.percentEncodedPath = path + "/api/v1/families/\(Self.segment(familyID))" + base + sub
        let items = query.compactMap { name, value in value.map { URLQueryItem(name: name, value: $0) } }
        if !items.isEmpty {
            components.queryItems = items
            // A "+" in a name would arrive as a space.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        var request = URLRequest(
            url: components.url ?? server, cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private func data(for request: URLRequest) async throws -> Data {
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw Self.failure(error)
        }
        guard let http = response as? HTTPURLResponse else { throw FilesError.unreachable(FilesError.noAnswer) }
        guard (200..<300).contains(http.statusCode) else { throw FilesError(status: http.statusCode, body: data) }
        return data
    }

    /// PUTs a file's bytes, streamed from disk.
    private func send<T: Decodable & Sendable>(
        _ file: URL, _ sub: String, query: [(String, String?)],
        progress: Progress?
    ) async throws -> T {
        var request = request("PUT", sub, query: query, timeout: Self.transferTimeout)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let sent = request
        let data = try await transfer(progress) { session, finish in
            session.uploadTask(with: sent, fromFile: file) { data, response, error in
                finish(
                    Result {
                        if let error { throw error }
                        guard let http = response as? HTTPURLResponse else {
                            throw FilesError.unreachable(FilesError.noAnswer)
                        }
                        let body = data ?? Data()
                        guard (200..<300).contains(http.statusCode) else {
                            throw FilesError(status: http.statusCode, body: body)
                        }
                        return body
                    })
            }
        }
        return try Self.decode(data)
    }

    /// Runs a transfer's task, its progress as a child of `progress` (all of what is left of it), and
    /// cancels it with the calling task.
    private func transfer<T: Sendable>(
        _ progress: Progress?,
        _ make: (URLSession, @escaping @Sendable (Result<T, any Error>) -> Void) -> URLSessionTask
    ) async throws -> T {
        try Task.checkCancellation()
        let box = FilesTaskBox()
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, any Error>) in
                    let task = make(session) { continuation.resume(with: $0) }
                    if let progress {
                        let left = progress.totalUnitCount - progress.completedUnitCount
                        if left > 0 { progress.addChild(task.progress, withPendingUnitCount: left) }
                    }
                    box.start(task)
                }
            } onCancel: {
                box.cancel()
            }
        } catch {
            throw Self.failure(error)
        }
    }

    private static func failure(_ error: any Error) -> any Error {
        switch error {
        case is FilesError, is CancellationError: error
        case let error as URLError where error.code == .cancelled: CancellationError()
        case is URLError: FilesError.unreachable(error.localizedDescription)
        // The disk: no space for the download, the file to upload gone.
        default: error
        }
    }

    /// The start of an error's body, which a download leaves in a file.
    private static func start(of file: URL) -> Data {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return Data() }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 64 * 1024)) ?? Data()
    }
}

// MARK: - Contents

nonisolated extension FilesAPI {
    /// Downloads a file's contents to `destination` (replacing what is there); `version`: an
    /// earlier (or the expected) content's hash.
    func download(_ id: String, version: String? = nil, to destination: URL, progress: Progress? = nil) async throws {
        var request = request(
            "GET", "/items/\(Self.segment(id))/content", query: [("version", version)],
            timeout: Self.transferTimeout)
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        let sent = request
        try await transfer(progress) { session, finish in
            session.downloadTask(with: sent) { file, response, error in
                finish(
                    Result {
                        if let error { throw error }
                        guard let file, let http = response as? HTTPURLResponse else {
                            throw FilesError.unreachable(FilesError.noAnswer)
                        }
                        guard (200..<300).contains(http.statusCode) else {
                            throw FilesError(status: http.statusCode, body: Self.start(of: file))
                        }
                        // The file is gone once this handler returns.
                        try? FileManager.default.removeItem(at: destination)
                        try FileManager.default.moveItem(at: file, to: destination)
                    })
            }
        }
    }

    /// Stores a new file in the root. 409 (a taken name without `rename`): `FilesError.conflict`.
    @discardableResult
    func upload(_ file: URL, as upload: FilesUpload, progress: Progress? = nil) async throws -> FilesUploadResult {
        var query: [(String, String?)] = [
            ("parentId", Self.root), ("name", upload.name), ("hash", upload.hash), ("mtime", String(upload.mtime))
        ]
        if !upload.tags.isEmpty {
            query.append(("tags", String(bytes: try JSONEncoder().encode(upload.tags), encoding: .utf8)))
        }
        if let names = upload.finderTags, !names.isEmpty {
            query.append(("finderTags", String(bytes: try JSONEncoder().encode(names), encoding: .utf8)))
        }
        if upload.peopleEdited { query.append(("peopleEdited", "1")) }
        if !upload.tagColors.isEmpty {
            query.append(("tagColors", String(bytes: try JSONEncoder().encode(upload.tagColors), encoding: .utf8)))
        }
        if let folder = upload.folder, !folder.isEmpty { query.append(("folder", folder)) }
        if upload.ifNew { query.append(("ifNew", "1")) }
        if upload.rename { query.append(("rename", "1")) }
        if let source = upload.source { query.append(("source", source.rawValue)) }
        return try await send(file, "/upload", query: query, progress: progress)
    }

    /// Gives a file new contents. `FilesError.conflict` with the server's item when `base` isn't its
    /// current hash.
    @discardableResult
    func replaceContent(
        of id: String, with file: URL, as new: FilesReplacement,
        progress: Progress? = nil
    ) async throws -> FilesItem {
        let answer: FilesItemAnswer = try await send(
            file, "/items/\(Self.segment(id))/content",
            query: [("base", new.base), ("hash", new.hash), ("mtime", String(new.mtime))], progress: progress)
        return try Self.item(answer)
    }

    @discardableResult
    func restoreVersion(_ hash: String, of id: String) async throws -> FilesItem {
        try await itemAnswer("POST", "/items/\(Self.segment(id))/versions/\(Self.segment(hash))/restore")
    }

    /// The text a device read of a file (202: the server indexes it).
    @discardableResult
    func uploadText(_ text: FilesTextUpload, for id: String) async throws -> FilesTextResult {
        try await json(
            "PUT", "/items/\(Self.segment(id))/text", body: JSONEncoder().encode(text),
            timeout: Self.transferTimeout)
    }
}

// MARK: - Changing

nonisolated extension FilesAPI {
    @discardableResult
    func update(_ id: String, _ patch: FilesPatch) async throws -> FilesItem {
        try await itemAnswer("PATCH", "/items/\(Self.segment(id))", body: JSONEncoder().encode(patch))
    }

    @discardableResult
    func trash(_ id: String) async throws -> FilesItem {
        try await itemAnswer("POST", "/items/\(Self.segment(id))/trash")
    }

    /// Out of the trash, back in the root.
    @discardableResult
    func restore(_ id: String) async throws -> FilesItem {
        try await itemAnswer("POST", "/items/\(Self.segment(id))/restore")
    }

    /// Deletes something in the trash for good.
    func delete(_ id: String) async throws {
        _ = try await data(for: request("DELETE", "/items/\(Self.segment(id))"))
    }
}

/// The running task of a transfer, cancelled at once when the cancellation came first.
nonisolated private final class FilesTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    private var cancelled = false

    func start(_ task: URLSessionTask) {
        let cancelled = lock.withLock {
            self.task = task
            return self.cancelled
        }
        // A cancelled task still calls its handler, resumed or not.
        if cancelled { task.cancel() }
        task.resume()
    }

    func cancel() {
        let task = lock.withLock {
            cancelled = true
            return self.task
        }
        task?.cancel()
    }
}
