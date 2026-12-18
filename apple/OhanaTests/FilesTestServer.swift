import CryptoKit
import FileProvider
import Foundation
import Testing
@testable import Ohana

// What the tests of the family's files share: a small server in memory, and how a call fails.

/// The routes of server/lib/knowledge/files/ as far as the tests need them.
nonisolated final class FakeFiles: @unchecked Sendable {
    struct Node {
        var id: String
        var parent: String?
        var folder: Bool
        var name: String
        var hash: String?
        var size = 0
        var mtime: Int64 = 1_700_000_000_000
        var tags: [String] = []
        var trashedWith: String?
        var change = 0
    }

    struct Request {
        var line: String
        var query: [String: String]
        var body: Data
        var headers: [String: String]
    }

    private static let registry = NSLock()
    nonisolated(unsafe) private static var servers: [String: FakeFiles] = [:]
    static func server(_ host: String) -> FakeFiles? { registry.withLock { servers[host] } }

    let host = UUID().uuidString.lowercased()
    private let lock = NSRecursiveLock()
    var state = State()
    struct State {
        var nodes: [String: Node] = ["r0": Node(id: "r0", parent: nil, folder: true, name: "")]
        var contents: [String: Data] = [:]
        var requests: [Request] = []
        var change = 1
        var next = 1
        var deleted: [(Int, String)] = []
        var canEdit = true
        var offline = false
        var saysWhere = true
        /// Answers these instead, by "METHOD /path" from /files on; used up from the front.
        var answers: [String: [(Int, String)]] = [:]
        var extra: [String: String] = [:]
        /// Done before such a request is answered, once: what someone else does meanwhile.
        var meanwhile: [String: [@Sendable (FakeFiles) -> Void]] = [:]
        var delay: Double = 0
    }

    init() { Self.registry.withLock { Self.servers[host] = self } }

    func with<T>(_ work: (FakeFiles) -> T) -> T { lock.withLock { work(self) } }

    var canEdit: Bool {
        get { lock.withLock { state.canEdit } }
        set { lock.withLock { state.canEdit = newValue } }
    }
    var offline: Bool {
        get { lock.withLock { state.offline } }
        set { lock.withLock { state.offline = newValue } }
    }
    /// Whether items say with what they were trashed.
    var saysWhere: Bool {
        get { lock.withLock { state.saysWhere } }
        set { lock.withLock { state.saysWhere = newValue } }
    }
    var requests: [Request] { lock.withLock { state.requests } }
    var lines: [String] { requests.map(\.line) }
    func count(_ prefix: String) -> Int { lines.filter { $0.hasPrefix(prefix) }.count }
    func answer(_ line: String, _ status: Int, _ body: String = "{}") {
        lock.withLock { state.answers[line, default: []].append((status, body)) }
    }
    /// What another device does just before `line` is answered; one per request.
    func meanwhile(_ line: String, _ work: @escaping @Sendable (FakeFiles) -> Void) {
        lock.withLock { state.meanwhile[line, default: []].append(work) }
    }
    /// How long every answer takes, in seconds.
    var delay: Double {
        get { lock.withLock { state.delay } }
        set { lock.withLock { state.delay = newValue } }
    }

    /// A route outside /knowledge/files.
    func extra(_ path: String, _ body: String) { lock.withLock { state.extra[path] = body } }

    func node(_ id: String) -> Node? { lock.withLock { state.nodes[id] } }
    func data(_ id: String) -> String? {
        lock.withLock { state.nodes[id]?.hash.flatMap { state.contents[$0] } }.flatMap {
            String(bytes: $0, encoding: .utf8)
        }
    }
    func names(in parent: String = "r0") -> [String] {
        lock.withLock {
            state.nodes.values.filter { $0.parent == parent && $0.trashedWith == nil }.map(\.name).sorted()
        }
    }
    func named(_ name: String) -> Node? { lock.withLock { state.nodes.values.first { $0.name == name } } }

    static func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    @discardableResult
    func add(_ name: String, _ text: String? = nil, in parent: String = "r0", tags: [String] = []) -> String {
        lock.withLock {
            let id = "n\(state.next)"
            state.next += 1
            var node = Node(id: id, parent: parent, folder: text == nil, name: name, tags: tags)
            if let text { store(Data(text.utf8), in: &node) }
            node.change = bump()
            state.nodes[id] = node
            return id
        }
    }

    func edit(_ id: String, _ text: String) {
        lock.withLock {
            guard var node = state.nodes[id] else { return }
            store(Data(text.utf8), in: &node)
            node.change = bump()
            state.nodes[id] = node
        }
    }

    func trash(_ id: String) {
        lock.withLock {
            for each in below(id) where state.nodes[each]?.trashedWith == nil {
                let change = bump()
                state.nodes[each]?.trashedWith = id
                state.nodes[each]?.change = change
            }
        }
    }

    /// Out of the trash, where it was.
    func restore(_ id: String) {
        lock.withLock {
            for each in below(id) {
                let change = bump()
                state.nodes[each]?.trashedWith = nil
                state.nodes[each]?.change = change
            }
        }
    }

    func purge(_ id: String) {
        lock.withLock {
            for each in below(id) {
                state.nodes[each] = nil
                let change = bump()
                state.deleted.append((change, each))
            }
        }
    }

    func below(_ id: String) -> [String] {
        [id] + state.nodes.values.filter { $0.parent == id }.map(\.id).sorted().flatMap(below)
    }

    func bump() -> Int {
        state.change += 1
        return state.change
    }

    func store(_ data: Data, in node: inout Node) {
        let hash = Self.sha(data)
        state.contents[hash] = data
        node.hash = hash
        node.size = data.count
    }

    func json(_ node: Node) -> [String: Any] {
        var item: [String: Any] = [
            "id": node.id, "parentId": node.parent ?? NSNull(), "kind": node.folder ? "folder" : "file",
            "name": node.name,
            "path": node.name, "hash": node.hash ?? NSNull(), "size": node.size, "mtime": node.mtime,
            "createdAt": "2026-03-01T10:00:00.000Z", "tags": node.tags, "trashed": node.trashedWith != nil,
            "isNew": false,
            "documentId": node.folder ? NSNull() : "d-\(node.id)", "excluded": false, "canEdit": state.canEdit,
            "version": "\(node.change)"
        ]
        if state.saysWhere { item["trashedWith"] = node.trashedWith ?? NSNull() }
        return item
    }

    func encode(_ object: Any) -> Data { (try? JSONSerialization.data(withJSONObject: object)) ?? Data() }
    func item(_ node: Node, _ status: Int = 200) -> (Int, Data) { (status, encode(["item": json(node)])) }
    func error(_ status: Int, _ message: String, _ node: Node? = nil) -> (Int, Data) {
        (status, encode(node.map { ["error": message, "item": json($0)] } ?? ["error": message]))
    }

    func taken(_ name: String, in parent: String, but id: String? = nil) -> Node? {
        let key = FilesAPI.nameKey(name)
        return state.nodes.values.first {
            $0.parent == parent && $0.trashedWith == nil && $0.id != id && FilesAPI.nameKey($0.name) == key
        }
    }

    func respond(_ method: String, _ url: URL, _ body: Data, _ headers: [String: String]) -> (Int, Data)? {
        lock.withLock {
            let query = Dictionary(
                (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map {
                    ($0.name, $0.value ?? "")
                },
                uniquingKeysWith: { $1 })
            let family = "/api/v1/families/f1"
            let full = url.path(percentEncoded: false)
            guard full.hasPrefix(family) else { return (404, Data()) }
            let sub = String(full.dropFirst(family.count))
            let path = sub.replacingOccurrences(of: "/knowledge/files", with: "")
            state.requests.append(Request(line: "\(method) \(path)", query: query, body: body, headers: headers))
            if state.offline { return nil }
            if state.meanwhile["\(method) \(path)"]?.isEmpty == false {
                state.meanwhile["\(method) \(path)"]?.removeFirst()(self)
            }
            if let answer = state.answers["\(method) \(path)"]?.first {
                state.answers["\(method) \(path)"]?.removeFirst()
                return (answer.0, Data(answer.1.utf8))
            }
            if let extra = state.extra[sub] { return (200, Data(extra.utf8)) }
            return route(
                Call(method: method, parts: path.split(separator: "/").map(String.init), query: query, body: body))
        }
    }

    func find(_ id: String) -> Node? { state.nodes[id == "root" ? "r0" : id] }

    func api(token: String? = "t0") -> FilesAPI {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FilesStubProtocol.self]
        return FilesAPI(
            server: URL(string: "http://\(host)")!, token: token, familyID: "f1",
            session: URLSession(configuration: configuration))
    }

    func provider(device: String = "MacBook", changed: @escaping @Sendable () -> Void = {}) -> FilesProvider {
        FilesProvider(api: api(), name: "Krug", device: device, changed: changed)
    }
}

nonisolated final class FilesStubProtocol: URLProtocol {
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while case let read = stream.read(&buffer, maxLength: buffer.count), read > 0 {
                body.append(buffer, count: read)
            }
            stream.close()
        }
        if let wait = request.url.flatMap({ FakeFiles.server($0.host() ?? "") })?.delay, wait > 0 {
            Thread.sleep(forTimeInterval: wait)
        }
        guard let url = request.url, let server = FakeFiles.server(url.host() ?? ""),
            let (status, data) = server.respond(
                request.httpMethod ?? "GET", url, body, request.allHTTPHeaderFields ?? [:])
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        client?.urlProtocol(
            self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!,
            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
