import Foundation
@testable import Ohana

/// The consent the tests give, apart from the app's own (their host is the app).
@MainActor
enum TestConsent {
    private static let suite: Void = {
        let name = "ohana-consent-tests"
        UserDefaults.standard.removePersistentDomain(forName: name)
        AIConsent.defaults = UserDefaults(suiteName: name)!
    }()

    static let host = "ai.example"

    /// Keeps consent apart from the app's; before the first use of `AIConsent` in a test.
    static func use() { _ = suite }

    /// The family's assistant as the server describes it.
    static func settings(host: String? = host, configured: Bool = true) -> AssistantSettings {
        AssistantSettings(configured: configured, canEdit: true, model: "m", allowWrites: true, providerHost: host,
                          documents: .init(allowed: false))
    }

    /// Signed in, with the assistant set up; `agreed`: and the person agreed to its provider.
    static func signIn(_ store: AssistantChatStore, agreed: Bool = true) {
        use()
        store.api.client.account = "u1"
        store.setSettings(settings())
        if agreed { AIConsent(api: store.api).agree(to: settings().provider) }
    }
}

/// A server of its own host for each test: answers by the end of the path, and keeps what it was asked.
nonisolated final class ConsentServer: @unchecked Sendable {
    struct Request {
        var line: String
        var body: Data
        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:] }
    }

    let host = "consent-\(UUID().uuidString.lowercased()).example"
    private let lock = NSLock()
    private var answers: [String: (Int, String)] = [:]
    private var log: [Request] = []

    init() { ConsentStubProtocol.add(self) }

    var requests: [Request] { lock.withLock { log } }
    /// What went to the server but for reading.
    var sent: [Request] { requests.filter { !$0.line.hasPrefix("GET ") } }
    func sent(_ path: String) -> [Request] { sent.filter { $0.line.hasSuffix(path) } }

    /// Answers "POST /ai/letter" (`line`, its path's end) with `body`; everything else is `{}`.
    func answer(_ line: String, _ body: String, status: Int = 200) {
        lock.withLock { answers[line] = (status, body) }
    }

    /// The assistant is set up with the provider at `host`; `old`: a server from before the consent.
    func assistant(host: String = "ai.example", configured: Bool = true, old: Bool = false) {
        let new = old ? "" : #","providerHost":"\#(host)","documents":{"allowed":false,"at":null,"by":null}"#
        answer("GET /ai/settings", """
        {"configured":\(configured),"canEdit":true,"baseUrl":"https://\(host)/v1","model":"m","allowWrites":true\(new)}
        """)
    }

    func respond(_ method: String, _ path: String, _ body: Data) -> (Int, Data) {
        lock.withLock {
            log.append(Request(line: "\(method) \(path)", body: body))
            let answer = answers.first { line, _ in
                let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
                return parts[0] == method && path.hasSuffix(parts[1])
            }?.value
            return (answer?.0 ?? 200, Data((answer?.1 ?? "{}").utf8))
        }
    }

    @MainActor
    func client(account: String? = "u1") -> APIClient {
        TestConsent.use()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ConsentStubProtocol.self]
        let client = APIClient(baseURL: URL(string: "https://\(host)")!, token: "t",
                               session: URLSession(configuration: config))
        client.account = account
        return client
    }

    @MainActor
    func api(account: String? = "u1") -> FamilyAPI { FamilyAPI(client: client(account: account), familyID: "f1") }
}

nonisolated final class ConsentStubProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var servers: [String: ConsentServer] = [:]

    static func add(_ server: ConsentServer) { lock.withLock { servers[server.host] = server } }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let server = Self.lock.withLock({ Self.servers[url.host() ?? ""] }) else { return }
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(buffer, count: count)
            }
        }
        let (status, data) = server.respond(request.httpMethod ?? "GET", url.path(percentEncoded: false), body)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
