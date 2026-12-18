import Foundation
import Testing
@testable import Ohana

/// Administration → Server: the settings as the server sends them, the bodies the page sends back.
@MainActor
@Suite(.serialized)
struct ServerSettingsTests {
    static let full = """
    {"settings":{"modules":{"disabled":["health"]},"timeZone":"Europe/Berlin",
    "backup":{"keep":7,"hour":3,"s3":{"endpoint":"https://s3.test","bucket":"ohana","region":"auto","prefix":"",
    "pathStyle":false,"accessKeyId":"AKID","hasSecretAccessKey":true,"hasEncryptionKey":true,"encryptionKeyId":"ab12"}},
    "notifications":{"notifyHour":7,"digestWeekday":0,"digestHour":18,"digestGeocode":true},
    "services":{"pushRelayUrl":"https://relay.test","holidaysUrl":"","aiAllowPrivateEndpoint":false},
    "passkeys":{"rpName":"Ohana"},"advanced":{"workerTickSeconds":60,"apptTickSeconds":15,"newThing":3}},
    "defaults":{"advanced":{"workerTickSeconds":60,"apptTickSeconds":15},
    "services":{"pushRelayUrl":"https://relay.test"}}}
    """

    private func decode(_ json: String) throws -> ServerSettingsAnswer {
        try JSONDecoder().decode(ServerSettingsAnswer.self, from: Data(json.utf8))
    }

    private func object(_ value: JSONValue?) throws -> [String: Any] {
        let data = try JSONEncoder().encode(value ?? .null)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: Decoding

    @Test func decodesEverything() throws {
        let answer = try decode(Self.full)
        let settings = answer.settings
        #expect(settings.strings(.disabledModules) == ["health"])
        #expect(settings.string(.timeZone) == "Europe/Berlin")
        #expect(settings.int(.backupKeep) == 7 && settings.int(.backupHour) == 3)
        #expect(settings.string(.endpoint) == "https://s3.test" && settings.bool(.pathStyle) == false)
        #expect(settings.bool(.hasSecretAccessKey) == true && settings.string(.encryptionKeyId) == "ab12")
        #expect(settings.int(.digestWeekday) == 0 && settings.bool(.digestGeocode) == true)
        #expect(settings.string(.holidaysUrl) == "")
        #expect(settings.string(.rpName) == "Ohana")
        #expect(settings.advancedKeys == ["workerTickSeconds", "apptTickSeconds", "newThing"])
        #expect(answer.defaults?.int(.advanced("apptTickSeconds")) == 15)
    }

    @Test func toleratesMissingAndOddFields() throws {
        let answer = try decode("""
        {"settings":{"timeZone":5,"backup":{"s3":{"endpoint":null}},"services":"x"}}
        """)
        #expect(answer.defaults == nil)
        #expect(answer.settings.string(.timeZone) == nil)
        #expect(answer.settings.string(.endpoint) == nil)
        #expect(answer.settings.string(.pushRelayUrl) == nil)
        #expect(!answer.settings.has("modules") && answer.settings.has("backup"))
        #expect(answer.settings.advancedKeys.isEmpty)
        #expect(throws: (any Error).self) { try decode("{}") }
    }

    @Test func backupTestInWords() throws {
        let works = try JSONDecoder().decode(ServerBackupTest.self, from: Data(#"{"ok":true}"#.utf8))
        #expect(works.trouble() == nil)
        let refused = try JSONDecoder().decode(ServerBackupTest.self, from: Data(
            #"{"ok":false,"problem":{"code":"refused","status":403}}"#.utf8))
        #expect(refused.trouble(in: Locale(identifier: "en")) == "The backup storage refused it (403).")
        let unknown = try JSONDecoder().decode(ServerBackupTest.self, from: Data(
            #"{"ok":false,"problem":{"code":"bucket_missing"},"error":"No such bucket."}"#.utf8))
        #expect(unknown.trouble() == "No such bucket.")
        let region = try JSONDecoder().decode(ServerBackupTest.self, from: Data(
            #"{"ok":false,"problem":{"code":"wrong_region","region":"eu-west-1"}}"#.utf8))
        #expect(region.trouble(in: Locale(identifier: "en")) == "The bucket is in another region (eu-west-1).")
        let silent = try JSONDecoder().decode(ServerBackupTest.self, from: Data(#"{"ok":false,"problem":null}"#.utf8))
        #expect(silent.trouble(in: Locale(identifier: "en")) == "The backup storage can’t be used.")
    }

    @Test func readsTheReasonsByField() {
        let message = "backup.keep: must be between 0 and 365; timeZone: must be a time zone"
        let reasons = ServerSettingsPatch.reasons(message)
        #expect(reasons == ["backup.keep": "must be between 0 and 365", "timeZone": "must be a time zone"])
        #expect(ServerSettingsPatch.reasons("The settings must be an object").isEmpty)
    }

    // MARK: Bodies

    @Test func sendsOnlyWhatChanged() throws {
        let saved = try decode(Self.full).settings
        var draft = saved
        #expect(ServerSettingsPatch.diff(from: saved, to: draft) == nil)
        draft[.bucket] = .string("family")
        draft[.endpoint] = nil
        draft[.advanced("workerTickSeconds")] = .number(30)
        draft[.hasSecretAccessKey] = .bool(false)
        let body = try object(ServerSettingsPatch.diff(from: saved, to: draft))
        let storage = try #require((body["backup"] as? [String: Any])?["s3"] as? [String: Any])
        #expect(Set(body.keys) == ["backup", "advanced"])
        #expect(Set(storage.keys) == ["bucket", "endpoint"])
        #expect(storage["bucket"] as? String == "family" && storage["endpoint"] is NSNull)
        #expect((body["advanced"] as? [String: Any])?["workerTickSeconds"] as? Int == 30)
    }

    @Test func secretsOnlyWhenTyped() throws {
        let saved = try decode(Self.full).settings
        let withSecret = try object(ServerSettingsPatch.test(saved, secret: "s3cr3t"))
        let storage = try #require((withSecret["backup"] as? [String: Any])?["s3"] as? [String: Any])
        #expect(storage["secretAccessKey"] as? String == "s3cr3t")
        #expect(storage["bucket"] as? String == "ohana" && storage["hasSecretAccessKey"] == nil)
        let without = try object(ServerSettingsPatch.test(saved, secret: ""))
        #expect(((without["backup"] as? [String: Any])?["s3"] as? [String: Any])?["secretAccessKey"] == nil)
    }

    @Test func encryptionKeyConfirmation() throws {
        let first = try object(ServerSettingsPatch.encryptionKey("KEY", replacing: false))
        #expect(first["confirmEncryptionKeyChange"] == nil)
        let change = try object(ServerSettingsPatch.encryptionKey("KEY", replacing: true))
        #expect(change["confirmEncryptionKeyChange"] as? Bool == true)
        let remove = try object(ServerSettingsPatch.encryptionKey(nil, replacing: true))
        #expect(((remove["backup"] as? [String: Any])?["s3"] as? [String: Any])?["encryptionKey"] is NSNull)
        #expect(remove["confirmEncryptionKeyChange"] as? Bool == true)
    }

    // MARK: Key and presets

    @Test func generatesKeys() {
        let key = BackupEncryptionKey.generate()
        #expect(Data(base64Encoded: key)?.count == 32)
        #expect(key.count == 44)
        #expect(BackupEncryptionKey.generate() != key)
        #expect(BackupEncryptionKey.normalized(" \(key.prefix(20))\n\(key.dropFirst(20)) ") == key)
        #expect(BackupEncryptionKey.normalized(Data(count: 16).base64EncodedString()) == nil)
        #expect(BackupEncryptionKey.normalized("not a key") == nil)
    }

    @Test func endpointPresets() {
        let cloudflare = BackupStoragePreset.cloudflareR2.fill(account: " ABC123 ", region: "eu-west-1")
        #expect(cloudflare?.endpoint == "https://abc123.r2.cloudflarestorage.com" && cloudflare?.region == "auto")
        #expect(BackupStoragePreset.cloudflareR2.fill(account: "", region: nil) == nil)
        #expect(BackupStoragePreset.aws.fill(region: "auto")?.endpoint == "https://s3.eu-central-1.amazonaws.com")
        #expect(BackupStoragePreset.aws.fill(region: "us-east-2")?.region == "us-east-2")
        let backblaze = BackupStoragePreset.backblaze.fill(region: nil)
        #expect(backblaze?.endpoint == "https://s3.eu-central-003.backblazeb2.com")
        #expect(BackupStoragePreset.hetzner.fill(region: "nbg1")?.endpoint == "https://nbg1.your-objectstorage.com")
        #expect(BackupStoragePreset.hetzner.fill(region: "auto")?.region == "fsn1")
        #expect(BackupStoragePreset.other.fill(region: "x") == nil)
        #expect(BackupStoragePreset.cloudflareR2.asksForAccount && !BackupStoragePreset.aws.asksForAccount)
    }

    // MARK: Who sees it

    @Test func onlyAdministratorsOutsideTheDemo() throws {
        func account(admin: Bool) throws -> UserAccount {
            try JSONDecoder().decode(MeResponse.self, from: Data("""
            {"user":{"id":"u1","email":"a@test","name":"A","preferredLanguage":"en","onboardingStep":"COMPLETED",
            "isAdmin":\(admin),"hasPassword":true,"hasPasskey":true},"families":[]}
            """.utf8)).user
        }
        #expect(ServerSettingsAccess.isShown(account: try account(admin: true), isDemo: false))
        #expect(!ServerSettingsAccess.isShown(account: try account(admin: false), isDemo: false))
        #expect(!ServerSettingsAccess.isShown(account: try account(admin: true), isDemo: true))
        #expect(!ServerSettingsAccess.isShown(account: nil, isDemo: false))
        #expect(AdminTab.shown(account: try account(admin: true), isDemo: false).contains(.server))
        #expect(!AdminTab.shown(account: try account(admin: true), isDemo: true).contains(.server))
    }

    // MARK: The store against a stand-in server

    private func store(_ server: SettingsStubServer, refreshed: @escaping () -> Void = {},
                       errors: @escaping (any Error) -> Void = { _ in }) -> ServerSettingsStore {
        let client = APIClient(baseURL: URL(string: "http://\(server.host)")!, token: "t",
                               session: SettingsStubServer.session)
        return ServerSettingsStore(client: client, serverInfoChanged: { refreshed() }, showError: errors)
    }

    @Test func anOlderServerIsTooOld() async {
        let server = SettingsStubServer(settings: nil)
        let store = store(server)
        await store.load()
        #expect(store.phase == .tooOld)
    }

    @Test func savesAChangeAndRefreshesTheModules() async throws {
        let server = SettingsStubServer(settings: Self.full)
        var refreshed = 0
        let store = store(server) { refreshed += 1 }
        await store.load()
        #expect(store.phase == .loaded && store.backup?.configured == true)
        store.set(.digestHour, int: 19)
        await store.commit()
        store.set(.disabledModules, .array([]), when: .later)
        await store.commit()
        let patches = server.bodies("PATCH /api/v1/admin/settings")
        #expect(patches.count == 2)
        #expect(patches.first == #"{"notifications":{"digestHour":19}}"#)
        #expect(patches.last == #"{"modules":{"disabled":[]}}"#)
        #expect(refreshed == 1)
        #expect(store.saved.int(.digestHour) == 19)
    }

    @Test func savesTheStorageWhole() async throws {
        let server = SettingsStubServer(settings: Self.full)
        let store = store(server)
        await store.load()
        store.set(.bucket, optional: " family ", when: .now)
        await store.commit()
        #expect(server.bodies("PATCH /api/v1/admin/settings").isEmpty)
        #expect(store.storageChanged)
        store.set(.digestHour, int: 20)
        await store.commit()
        #expect(server.bodies("PATCH /api/v1/admin/settings") == [#"{"notifications":{"digestHour":20}}"#])
        #expect(store.draft.string(.bucket) == "family")

        server.refuse = "backup.s3: The backup isn't set up completely: bucket missing"
        #expect(await store.saveStorage(secret: nil) == false)
        #expect(store.error(.storageGroup) == "The backup isn't set up completely: bucket missing")
        #expect(store.draft.string(.bucket) == "family")

        server.refuse = nil
        #expect(await store.saveStorage(secret: "s3cr3t"))
        let sent = try #require(server.bodies("PATCH /api/v1/admin/settings").last)
        let body = try #require(JSONSerialization.jsonObject(with: Data(sent.utf8)) as? [String: Any])
        let storage = try #require((body["backup"] as? [String: Any])?["s3"] as? [String: Any])
        #expect(storage.count == 2 && storage["bucket"] as? String == "family")
        #expect(storage["secretAccessKey"] as? String == "s3cr3t")
        #expect(!store.storageChanged && store.error(.storageGroup) == nil)
    }

    @Test func aRefusalGoesBackAndShowsAtTheField() async {
        let server = SettingsStubServer(settings: Self.full)
        server.refuse = "timeZone: must be a time zone like Europe/Berlin"
        var banner: [String] = []
        let store = store(server, errors: { banner.append($0.localizedDescription) })
        await store.load()
        store.set(.timeZone, string: "Mars/Olympus", when: .later)
        await store.commit()
        #expect(store.draft.string(.timeZone) == "Europe/Berlin")
        #expect(store.error(.timeZone) == "must be a time zone like Europe/Berlin")
        #expect(banner.isEmpty)
        server.refuse = "The settings must be an object"
        store.set(.rpName, string: "Family", when: .later)
        await store.commit()
        #expect(banner.count == 1 && store.draft.string(.rpName) == "Ohana")
    }
}

/// Answers the settings routes in memory, per host; records the bodies. Nothing leaves the test.
nonisolated final class SettingsStubServer: @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var servers: [String: SettingsStubServer] = [:]

    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SettingsStubProtocol.self]
        return URLSession(configuration: configuration)
    }()

    let host = UUID().uuidString.lowercased()
    private let lock = NSLock()
    private var settings: [String: Any]?
    private var log: [(line: String, body: String)] = []
    private var refusal: String?

    init(settings json: String?) {
        let answer = json.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        settings = answer?["settings"] as? [String: Any]
        Self.lock.withLock { Self.servers[host] = self }
    }

    static func server(_ host: String) -> SettingsStubServer? { lock.withLock { servers[host] } }

    var refuse: String? {
        get { lock.withLock { refusal } }
        set { lock.withLock { refusal = newValue } }
    }

    func bodies(_ line: String) -> [String] { lock.withLock { log.filter { $0.line == line }.map(\.body) } }

    func respond(_ method: String, _ path: String, _ body: Data) -> (Int, Data) {
        lock.withLock {
            log.append(("\(method) \(path)", String(bytes: body, encoding: .utf8) ?? ""))
            guard var current = settings else { return (404, Data(#"{"error":"Not found"}"#.utf8)) }
            switch (method, path) {
            case ("GET", "/api/v1/admin/backup"):
                let backup = #"{"configured":true,"lastAt":null,"databaseAt":null,"pending":0,"error":null}"#
                return (200, Data(backup.utf8))
            case ("GET", _):
                return (200, Self.json(["settings": current]))
            case ("PATCH", _):
                if let refusal { return (400, Self.json(["error": refusal])) }
                let patch = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
                current = Self.merge(current, patch)
                settings = current
                return (200, Self.json(["settings": current]))
            default:
                return (404, Data())
            }
        }
    }

    private static func merge(_ base: [String: Any], _ patch: [String: Any]) -> [String: Any] {
        var result = base
        for (key, value) in patch {
            if let inner = value as? [String: Any], let old = base[key] as? [String: Any] {
                result[key] = merge(old, inner)
            } else {
                result[key] = value
            }
        }
        return result
    }

    private static func json(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }
}

nonisolated final class SettingsStubProtocol: URLProtocol {
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let server = SettingsStubServer.server(url.host() ?? "") else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let (status, data) = server.respond(request.httpMethod ?? "GET", url.path(), sentBody)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private var sentBody: Data {
        guard let stream = request.httpBodyStream else { return request.httpBody ?? Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}
