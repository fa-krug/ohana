import CryptoKit
import Foundation
@testable import Ohana

/// The routes of the family's files as far as the inbox, the move, reading and scans need them, in
/// memory, one per test (by host). Nothing leaves the test. No folders, as on the server: an upload's
/// `folder` becomes tags.
nonisolated final class ImportServer: @unchecked Sendable {
    struct Node {
        var id: String
        var path: String
        var data: Data
        var tags: [String] = []
        var source: String?
        var isNew = false
        var trashed = false
        var pages: [String]?
        var checked = false
        /// A document the linked folder's file had took it over (text, summary): not unread.
        var adopted = false
        /// Its text is only its name, until a device that reads it sends one.
        var byName = false

        var hash: String { ImportServer.sha(data) }
        var name: String { path.split(separator: "/").last.map(String.init) ?? path }
    }

    struct Request {
        var line: String
        var query: [String: String]
        var body: Data

        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:] }
    }

    private static let registry = NSLock()
    nonisolated(unsafe) private static var servers: [String: ImportServer] = [:]
    static func server(_ host: String) -> ImportServer? { registry.withLock { servers[host] } }

    let host = UUID().uuidString.lowercased()
    private let lock = NSRecursiveLock()
    private var nodes: [Node] = []
    private var log: [Request] = []
    private var next = 1
    private var isOffline = false
    private var readBefore: Set<String> = []
    private var names = true
    private var scripted: [String: [(status: Int, body: String)]] = [:]
    private var hooks: [String: @Sendable () -> Void] = [:]
    private var fixed: [String: String] = [
        "/knowledge/status": "{}", "/knowledge/tags": #"{"tags":[]}"#,
        "/knowledge/files/folder-moved": #"{"removed":0,"left":0}"#
    ]

    init() { Self.registry.withLock { Self.servers[host] = self } }

    static func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    // MARK: Set up and looked at

    var offline: Bool {
        get { lock.withLock { isOffline } }
        set { lock.withLock { isOffline = newValue } }
    }
    var requests: [Request] { lock.withLock { log } }
    func lines(_ prefix: String = "") -> [String] { requests.map(\.line).filter { $0.hasPrefix(prefix) } }
    func requests(_ line: String) -> [Request] { requests.filter { $0.line == line } }
    var files: [Node] { lock.withLock { nodes } }
    func file(_ path: String) -> Node? { files.first { $0.path == path && !$0.trashed } }

    /// Answers the next request of `line` ("PUT /knowledge/files/upload") with this instead.
    func answer(_ line: String, _ status: Int, _ body: String = #"{"error":"No"}"#) {
        lock.withLock { scripted[line, default: []].append((status, body)) }
    }

    /// Runs before `line` is answered.
    func before(_ line: String, _ hook: (@Sendable () -> Void)?) { lock.withLock { hooks[line] = hook } }
    func always(_ path: String, _ body: String) { lock.withLock { fixed[path] = body } }
    /// The server takes a name standing in for a text (GET …/unread `byName`); off: an older one.
    var takesNames: Bool {
        get { lock.withLock { names } }
        set { lock.withLock { names = newValue } }
    }

    /// A file whose text is only its name, as an iPhone that can't read it sent it.
    @discardableResult
    func addByName(_ path: String, _ data: Data, pages: [String]) -> String {
        lock.withLock {
            let id = insert(path, data).id
            change(id) { node in
                node.pages = pages
                node.byName = true
            }
            return id
        }
    }

    /// The knowledge base has a document of a linked folder with these contents (read before): a file
    /// of the folder's move takes it over, as the server does.
    func knows(_ text: String) { _ = lock.withLock { readBefore.insert(Self.sha(Data(text.utf8))) } }

    @discardableResult
    func add(_ name: String, _ text: String, tags: [String] = []) -> String {
        lock.withLock {
            let id = insert(name, Data(text.utf8)).id
            change(id) { $0.tags = tags }
            return id
        }
    }

    private func insert(_ path: String, _ data: Data) -> Node {
        let node = Node(id: "n\(next)", path: path, data: data)
        next += 1
        nodes.append(node)
        return node
    }

    // MARK: Answering

    func respond(_ method: String, _ url: URL, _ body: Data) -> (Int, Data)? {
        let path = url.path(percentEncoded: false).replacingOccurrences(of: "/api/v1/families/f1", with: "")
        let line = "\(method) \(path)"
        lock.withLock { hooks[line] }?()
        return lock.withLock {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let query = Dictionary(items.map { ($0.name, $0.value ?? "") }) { $1 }
            if isOffline { return nil }
            log.append(Request(line: line, query: query, body: body))
            if let answer = scripted[line]?.first {
                scripted[line]?.removeFirst()
                return (answer.status, Data(answer.body.utf8))
            }
            if let body = fixed[path] { return (200, Data(body.utf8)) }
            let parts = path.split(separator: "/").map(String.init)
            if parts.starts(with: ["knowledge", "files"]) {
                return route(method, Array(parts.dropFirst(2)), query, body)
            }
            if path == "/knowledge/documents" { return (200, encode(["documents": nodes.map(document)])) }
            return (200, Data("{}".utf8))
        }
    }

    private func route(_ method: String, _ parts: [String], _ query: [String: String], _ body: Data) -> (Int, Data) {
        switch (method, parts.first ?? "") {
        case ("GET", "lookup"):
            guard let node = nodes.first(where: { $0.hash == query["hash"] && !$0.trashed }) else { return missing }
            return item(node)
        case ("PUT", "upload"):
            return upload(query, body)
        case ("GET", "unread"):
            let reads = Set((query["reads"] ?? "").split(separator: ",").map(String.init))
            let wanted = nodes.filter { node in
                guard !node.trashed else { return false }
                let ext = (node.name as NSString).pathExtension.lowercased()
                return node.pages == nil && !node.adopted || node.byName && reads.contains(ext)
            }
            return (200, encode(["items": wanted.map(json), "byName": takesNames] as [String: Any]))
        case (_, "items"):
            return itemRoute(method, Array(parts.dropFirst()), body)
        default:
            return missing
        }
    }

    private func upload(_ query: [String: String], _ body: Data) -> (Int, Data) {
        guard Self.sha(body) == query["hash"] else { return (422, encode(["error": "wrong hash"])) }
        if query["ifNew"] == "1", let same = nodes.first(where: { $0.data == body && !$0.trashed }) {
            return (200, encode(["item": json(same), "duplicate": true]))
        }
        var name = query["name"] ?? ""
        if nodes.contains(where: { $0.path == name && !$0.trashed }) { name += " 2" }
        let id = insert(name, body).id
        // The folders' names after the tags given, each once whatever its case.
        var tags = (try? JSONDecoder().decode([String].self, from: Data((query["tags"] ?? "[]").utf8))) ?? []
        for part in (query["folder"] ?? "").split(separator: "/").map(String.init)
        where !tags.contains(where: { $0.lowercased() == part.lowercased() }) {
            tags.append(part)
        }
        change(id) { node in
            node.source = query["source"]
            node.isNew = query["source"] == "inbox"
            node.tags = tags
            node.adopted = readBefore.contains(node.hash)
        }
        return (201, encode(["item": json(nodes[nodes.count - 1]), "duplicate": false]))
    }

    private func itemRoute(_ method: String, _ parts: [String], _ body: Data) -> (Int, Data) {
        let id = parts.first ?? ""
        if id == "root" { return (200, encode(["items": nodes.map(json)])) }
        guard let node = nodes.first(where: { $0.id == id }) else { return missing }
        let input = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        switch (method, parts.count > 1 ? parts[1] : "") {
        case ("GET", "content"):
            return (200, node.data)
        case ("PUT", "text"):
            guard input["hash"] as? String == node.hash else { return (409, encode(["error": "changed"])) }
            change(id) { node in
                node.pages = input["pages"] as? [String]
                node.byName = input["byName"] as? Bool == true
                node.checked = node.checked || input["scansChecked"] as? Bool == true
            }
            return (202, encode(["id": "d-\(id)", "status": "pending"]))
        case ("POST", "trash"):
            change(id) { $0.trashed = true }
        case ("POST", "restore"):
            change(id) { $0.trashed = false }
        default:
            break
        }
        return item(nodes.first { $0.id == id } ?? node)
    }

    private func change(_ id: String, _ edit: (inout Node) -> Void) {
        guard let index = nodes.firstIndex(where: { $0.id == id }) else { return }
        edit(&nodes[index])
    }

    private var missing: (Int, Data) { (404, encode(["error": "Not found"])) }
    private func item(_ node: Node) -> (Int, Data) { (200, encode(["item": json(node)])) }
    private func encode(_ object: Any) -> Data { (try? JSONSerialization.data(withJSONObject: object)) ?? Data() }

    private func json(_ node: Node) -> [String: Any] {
        ["id": node.id, "parentId": "r0", "kind": "file", "name": node.name, "path": node.name, "hash": node.hash,
         "size": node.data.count, "mtime": 1, "tags": node.tags, "trashed": node.trashed, "isNew": node.isNew,
         "canEdit": true, "version": "1"]
    }

    private func document(_ node: Node) -> [String: Any] {
        ["id": "d-\(node.id)", "nodeId": node.id, "path": node.path, "name": node.name, "hash": node.hash]
    }

    // MARK: Clients

    private var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ImportStubProtocol.self]
        return URLSession(configuration: configuration)
    }

    var url: URL { URL(string: "http://\(host)") ?? URL(filePath: "/") }
    var filesAPI: FilesAPI { FilesAPI(server: url, token: "t0", familyID: "f1", session: session) }
    @MainActor var familyAPI: FamilyAPI {
        FamilyAPI(client: APIClient(baseURL: url, token: nil, session: session), familyID: "f1")
    }
}

nonisolated final class ImportStubProtocol: URLProtocol {
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let server = ImportServer.server(url.host() ?? ""),
              let (status, data) = server.respond(request.httpMethod ?? "GET", url, sentBody),
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private var sentBody: Data {
        guard let stream = request.httpBodyStream else { return request.httpBody ?? Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while case let read = stream.read(&buffer, maxLength: buffer.count), read > 0 {
            data.append(buffer, count: read)
        }
        return data
    }
}

/// A device of a test: its folders (all temporary), its settings, and a Trash that is a folder too.
@MainActor
final class ImportDevice {
    let server: ImportServer
    let root: URL
    let base: URL
    let defaults: UserDefaults
    let trashed = TrashLog()

    init(_ server: ImportServer = ImportServer(), root: URL? = nil) throws {
        self.server = server
        let temporary = FileManager.default.temporaryDirectory
        base = temporary.appending(path: "import-\(UUID().uuidString)", directoryHint: .isDirectory)
        self.root = root ?? base.appending(path: "Folder", directoryHint: .isDirectory)
        defaults = try Self.freshDefaults()
        for folder in [self.root, base.appending(path: "Trash")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        trashed.folder = base.appending(path: "Trash", directoryHint: .isDirectory)
    }

    private static func freshDefaults() throws -> UserDefaults {
        guard let defaults = UserDefaults(suiteName: "ohana-tests-\(UUID().uuidString)") else {
            throw CocoaError(.fileWriteUnknown)
        }
        return defaults
    }

    func clean() { try? FileManager.default.removeItem(at: base) }

    var location: KnowledgeLocation { KnowledgeLocation(server: server.url, familyID: "f1") }

    /// An indexer of this device; `linked`: the folder is the family's knowledge folder "k1", as marked.
    func indexer(linked: Bool = false) throws -> KnowledgeIndexer {
        let folder = KnowledgeFolder(location: location, defaults: defaults)
        if linked {
            try folder.remember(root, folderID: "k1")
            let marker = KnowledgeMarker(server: location.server, familyId: "f1", folderId: "k1")
            if case .gone = FolderMoved.marker(in: root) { try marker.write(in: root) }
        }
        let indexer = KnowledgeIndexer(api: server.familyAPI, folder: folder, directory: base.appending(path: "data"),
                                       deviceName: "Test Mac")
        indexer.files = server.filesAPI
        return indexer
    }

    func parts(_ indexer: KnowledgeIndexer? = nil) throws -> KnowledgeServerFiles {
        var places = KnowledgeServerFiles.Places(directory: base.appending(path: "data"),
                                                 scans: base.appending(path: "scans"))
        places.defaults = defaults
        let trashed = trashed
        places.trash = { try trashed.take($0) }
        let made = KnowledgeServerFiles(api: server.familyAPI, files: server.filesAPI,
                                        indexer: try indexer ?? self.indexer(), places: places)
        made.inbox.interval = 0
        made.inbox.names = { [] }
        made.move.interval = 0
        made.move.downloads = { .unlimited }
        made.inbox.downloads = { .unlimited }
        made.reader.downloads = { .unlimited }
        return made
    }

    @discardableResult
    func write(_ text: String, _ path: String) throws -> URL {
        let file = root.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        return file
    }

    func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: root.appending(path: path).path(percentEncoded: false))
    }
}

/// The test's Trash: moves what it gets into a folder, or refuses.
nonisolated final class TrashLog: @unchecked Sendable {
    private let lock = NSLock()
    private var taken: [String] = []
    private var refuses = false
    var folder = URL(filePath: "/dev/null")

    var names: [String] { lock.withLock { taken } }
    var refusing: Bool {
        get { lock.withLock { refuses } }
        set { lock.withLock { refuses = newValue } }
    }

    func take(_ url: URL) throws {
        if refusing { throw CocoaError(.featureUnsupported) }
        try FileManager.default.moveItem(at: url, to: folder.appending(path: UUID().uuidString))
        lock.withLock { taken.append(url.lastPathComponent) }
    }
}
