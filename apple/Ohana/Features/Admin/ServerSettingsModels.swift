import CryptoKit
import Foundation

// The server's settings (server/lib/admin, GET / PATCH /api/v1/admin/settings): what used to be
// environment variables, now changed by its administrators. Only the secret the server starts with
// (`AUTH_SECRET`) stays in its environment.

/// Where a setting is in the settings' JSON, e.g. `backup.s3.bucket`.
nonisolated struct ServerSettingPath: Hashable, Sendable, CustomStringConvertible {
    let keys: [String]

    init(_ keys: String...) { self.keys = keys }
    init(keys: [String]) { self.keys = keys }

    /// "backup.s3.bucket": how the server names the field in an error.
    var description: String { keys.joined(separator: ".") }

    static let disabledModules = Self("modules", "disabled")
    static let timeZone = Self("timeZone")
    static let backupKeep = Self("backup", "keep")
    static let backupHour = Self("backup", "hour")
    static let endpoint = Self("backup", "s3", "endpoint")
    static let bucket = Self("backup", "s3", "bucket")
    static let region = Self("backup", "s3", "region")
    static let prefix = Self("backup", "s3", "prefix")
    static let pathStyle = Self("backup", "s3", "pathStyle")
    static let accessKeyId = Self("backup", "s3", "accessKeyId")
    static let hasSecretAccessKey = Self("backup", "s3", "hasSecretAccessKey")
    static let hasEncryptionKey = Self("backup", "s3", "hasEncryptionKey")
    static let encryptionKeyId = Self("backup", "s3", "encryptionKeyId")
    static let secretAccessKey = Self("backup", "s3", "secretAccessKey")
    static let encryptionKey = Self("backup", "s3", "encryptionKey")
    static let notifyHour = Self("notifications", "notifyHour")
    static let digestWeekday = Self("notifications", "digestWeekday")
    static let digestHour = Self("notifications", "digestHour")
    static let digestGeocode = Self("notifications", "digestGeocode")
    static let pushRelayUrl = Self("services", "pushRelayUrl")
    static let holidaysUrl = Self("services", "holidaysUrl")
    static let aiAllowPrivateEndpoint = Self("services", "aiAllowPrivateEndpoint")
    static let rpName = Self("passkeys", "rpName")

    /// The storage as a whole: where the server says it's incomplete.
    static let storageGroup = Self("backup", "s3")

    static func advanced(_ key: String) -> Self { Self("advanced", key) }

    /// What the storage form sends to the connection test, besides a typed secret.
    static let storage: [Self] = [.endpoint, .bucket, .region, .prefix, .pathStyle, .accessKeyId]
    /// What `GET /api/v1/server` tells the app.
    static let serverInfo: [Self] = [.disabledModules, .pushRelayUrl, .holidaysUrl]
    /// What the server tells but never takes.
    static let readOnlyKeys: Set<String> = ["hasSecretAccessKey", "hasEncryptionKey", "encryptionKeyId"]
}

/// The settings as the server sent them. Kept as JSON and read by path, so a field an older server
/// doesn't have is nil (its row hidden), one a newer server adds is kept, and a value of an
/// unexpected type doesn't break the page.
nonisolated struct ServerSettings: Codable, Equatable, Sendable {
    var json: [String: JSONValue]

    init(_ json: [String: JSONValue] = [:]) { self.json = json }

    init(from decoder: any Decoder) throws {
        json = (try? JSONValue(from: decoder))?.objectValue ?? [:]
    }

    func encode(to encoder: any Encoder) throws {
        try JSONValue.object(json).encode(to: encoder)
    }

    subscript(path: ServerSettingPath) -> JSONValue? {
        get { Self.value(at: path.keys[...], in: json) }
        set { Self.set(newValue, at: path.keys[...], in: &json) }
    }

    /// These settings with some values put in.
    func with(_ values: [ServerSettingPath: JSONValue?]) -> ServerSettings {
        var settings = self
        for (path, value) in values { settings[path] = value }
        return settings
    }

    func string(_ path: ServerSettingPath) -> String? { self[path]?.stringValue }
    func bool(_ path: ServerSettingPath) -> Bool? { self[path]?.boolValue }
    func int(_ path: ServerSettingPath) -> Int? { self[path]?.doubleValue.flatMap { Int(exactly: $0) } }
    func strings(_ path: ServerSettingPath) -> [String]? { self[path]?.arrayValue?.compactMap(\.stringValue) }

    /// The advanced tuning values the server has, by name.
    var advancedKeys: Set<String> {
        Set((json["advanced"]?.objectValue ?? [:]).filter { $0.value.doubleValue != nil }.keys)
    }

    /// Whether the server has this group at all (an older one may lack some).
    func has(_ group: String) -> Bool { json[group]?.objectValue != nil }

    private static func value(at keys: ArraySlice<String>, in object: [String: JSONValue]) -> JSONValue? {
        guard let key = keys.first, let value = object[key] else { return nil }
        if keys.count == 1 { return value == .null ? nil : value }
        return value.objectValue.flatMap { Self.value(at: keys.dropFirst(), in: $0) }
    }

    private static func set(_ value: JSONValue?, at keys: ArraySlice<String>, in object: inout [String: JSONValue]) {
        guard let key = keys.first else { return }
        if keys.count == 1 {
            object[key] = value ?? .null
            return
        }
        var inner = object[key]?.objectValue ?? [:]
        set(value, at: keys.dropFirst(), in: &inner)
        object[key] = .object(inner)
    }
}

/// GET /api/v1/admin/settings; PATCH answers only `settings`.
nonisolated struct ServerSettingsAnswer: Decodable, Sendable {
    var settings: ServerSettings
    var defaults: ServerSettings?

    init(settings: ServerSettings, defaults: ServerSettings? = nil) {
        self.settings = settings
        self.defaults = defaults
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        settings = try container.decode(ServerSettings.self, forKey: .settings)
        defaults = try? container.decodeIfPresent(ServerSettings.self, forKey: .defaults)
    }

    private enum CodingKeys: String, CodingKey { case settings, defaults }
}

/// POST /api/v1/admin/settings/backup/test.
nonisolated struct ServerBackupTest: Decodable, Equatable, Sendable {
    var works: Bool
    var problem: KnowledgeBackupProblem?
    var error: String?

    private enum CodingKeys: String, CodingKey {
        case works = "ok", problem, error
    }

    /// What to tell: nil when it works.
    func trouble(in locale: Locale = .current) -> String? {
        guard !works else { return nil }
        return problem?.text(in: locale) ?? error ?? String(localized: "The backup storage can’t be used.")
    }
}

/// The bodies the page sends: only what changed, secrets only when typed.
nonisolated enum ServerSettingsPatch {
    /// What differs between the saved settings and the edited ones (a value taken away is null);
    /// nil when nothing does. What the server only tells is never sent.
    static func diff(from saved: ServerSettings, to draft: ServerSettings) -> JSONValue? {
        let changes = diff(saved.json, draft.json)
        return changes.isEmpty ? nil : .object(changes)
    }

    private static func diff(_ old: [String: JSONValue], _ new: [String: JSONValue]) -> [String: JSONValue] {
        var changes: [String: JSONValue] = [:]
        for key in Set(old.keys).union(new.keys) where !ServerSettingPath.readOnlyKeys.contains(key) {
            let before = old[key] ?? .null, after = new[key] ?? .null
            guard before != after else { continue }
            if let oldObject = before.objectValue, let newObject = after.objectValue {
                let inner = diff(oldObject, newObject)
                if !inner.isEmpty { changes[key] = .object(inner) }
            } else {
                changes[key] = after
            }
        }
        return changes
    }

    /// A new encryption key (nil removes it); replacing or removing one needs the confirmation.
    static func encryptionKey(_ key: String?, replacing: Bool) -> JSONValue {
        var patch = body([.encryptionKey: key.map(JSONValue.string) ?? .null])
        if replacing, case var .object(object) = patch {
            object["confirmEncryptionKeyChange"] = .bool(true)
            patch = .object(object)
        }
        return patch
    }

    /// The connection test's body: the storage as it is in the form, with a secret typed but not saved.
    static func test(_ draft: ServerSettings, secret: String?) -> JSONValue {
        var values: [ServerSettingPath: JSONValue] = [:]
        for path in ServerSettingPath.storage { values[path] = draft[path] ?? .null }
        if let secret, !secret.isEmpty { values[.secretAccessKey] = .string(secret) }
        return body(values)
    }

    /// The paths a body changes, e.g. to show a refusal at its field.
    static func paths(of body: JSONValue, under keys: [String] = []) -> [ServerSettingPath] {
        guard let object = body.objectValue else { return [ServerSettingPath(keys: keys)] }
        return object.sorted { $0.key < $1.key }.flatMap { paths(of: $0.value, under: keys + [$0.key]) }
    }

    /// A refusal's reasons by field: the server writes "backup.s3.endpoint: must be …; notifications.…: …".
    static func reasons(_ message: String) -> [String: String] {
        var reasons: [String: String] = [:]
        for part in message.components(separatedBy: "; ") {
            guard let colon = part.range(of: ": ") else { continue }
            let key = String(part[..<colon.lowerBound])
            guard !key.isEmpty, !key.contains(" ") else { continue }
            reasons[key] = String(part[colon.upperBound...])
        }
        return reasons
    }

    static func body(_ values: [ServerSettingPath: JSONValue]) -> JSONValue {
        var settings = ServerSettings()
        for (path, value) in values { settings[path] = value }
        return .object(settings.json)
    }
}

/// The key that encrypts the backup: 32 random bytes, base64, made on the device.
nonisolated enum BackupEncryptionKey {
    static func generate() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }.base64EncodedString()
    }

    /// A key someone typed or pasted: base64 of exactly 32 bytes (spaces and line breaks ignored).
    static func normalized(_ text: String) -> String? {
        let compact = text.filter { !$0.isWhitespace }
        guard let data = Data(base64Encoded: compact), data.count == 32 else { return nil }
        return data.base64EncodedString()
    }
}

/// Endpoints of well-known S3-compatible storage, to start from.
nonisolated enum BackupStoragePreset: String, CaseIterable, Identifiable, Sendable {
    case cloudflareR2, aws, backblaze, hetzner, other

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cloudflareR2: "Cloudflare R2"
        case .aws: "Amazon S3"
        case .backblaze: "Backblaze B2"
        case .hetzner: "Hetzner Object Storage"
        case .other: String(localized: "Other")
        }
    }

    /// What it asks for first: R2 its account id; nil for none.
    var asksForAccount: Bool { self == .cloudflareR2 }

    /// The endpoint and region to fill in; `region` is what the form has (AWS, B2 and Hetzner put
    /// it in the address). Nil for *Other*, which leaves the form alone.
    func fill(account: String = "", region: String?) -> (endpoint: String, region: String)? {
        let typed = region?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        switch self {
        case .cloudflareR2:
            let id = account.trimmingCharacters(in: .whitespaces).lowercased()
            guard !id.isEmpty else { return nil }
            return ("https://\(id).r2.cloudflarestorage.com", "auto")
        case .aws:
            let region = typed.isEmpty || typed == "auto" ? "eu-central-1" : typed
            return ("https://s3.\(region).amazonaws.com", region)
        case .backblaze:
            let region = typed.hasPrefix("us-") || typed.hasPrefix("eu-") || typed.hasPrefix("ca-")
                ? typed : "eu-central-003"
            return ("https://s3.\(region).backblazeb2.com", region)
        case .hetzner:
            let region = ["fsn1", "nbg1", "hel1"].contains(typed) ? typed : "fsn1"
            return ("https://\(region).your-objectstorage.com", region)
        case .other:
            return nil
        }
    }
}

/// The advanced tuning values: their names, ranges and steps. Unknown ones (a newer server's) are
/// left out, so nothing is offered without a range.
nonisolated struct ServerTuning: Identifiable, Sendable {
    let key: String
    let title: LocalizedStringResource
    let range: ClosedRange<Int>
    var step = 1
    var unit: Unit = .count

    enum Unit: Sendable { case count, seconds, milliseconds, minutes, days, percent }

    var id: String { key }

    static let all: [ServerTuning] = [
        .init(key: "workerTickSeconds", title: "Worker round", range: 5...3600, step: 5, unit: .seconds),
        .init(key: "assistantTickMs", title: "Assistant round", range: 200...60_000, step: 100, unit: .milliseconds),
        .init(key: "assistantMaxConcurrent", title: "Assistant chats at once", range: 1...64),
        .init(key: "assistantNotifyAfterSeconds", title: "Notify about an answer after", range: 0...3600, step: 5,
              unit: .seconds),
        .init(key: "importMaxConcurrent", title: "Recipe imports at once", range: 1...32),
        .init(key: "bankSyncMaxConcurrent", title: "Bank syncs at once", range: 1...32),
        .init(key: "knowledgeMaxConcurrent", title: "Documents read at once", range: 1...32),
        .init(key: "knowledgeCardConcurrent", title: "Summaries at once", range: 1...32),
        .init(key: "knowledgeScanConcurrent", title: "Page scans at once", range: 1...32),
        .init(key: "apptTickSeconds", title: "Appointment round", range: 5...3600, step: 5, unit: .seconds),
        .init(key: "apptMaxConcurrent", title: "Appointment searches at once", range: 1...32),
        .init(key: "apptRequestTimeoutSeconds", title: "Appointment request timeout", range: 1...600, step: 5,
              unit: .seconds),
        .init(key: "apptRunLeaseMinutes", title: "Appointment search lease", range: 1...1440, unit: .minutes),
        .init(key: "apptRunRetentionDays", title: "Keep appointment runs", range: 1...3650, unit: .days),
        .init(key: "scheduleJitterPercent", title: "Search schedule jitter", range: 0...90, unit: .percent),
        .init(key: "doctolibConcurrency", title: "Doctolib requests at once", range: 1...32),
        .init(key: "profileCacheTtlDays", title: "Keep doctor profiles", range: 0...365, unit: .days)
    ]

    func text(_ value: Int) -> String {
        switch unit {
        case .count: value.formatted()
        case .seconds: Duration.seconds(value).formatted(.units(allowed: [.minutes, .seconds], width: .abbreviated))
        case .milliseconds: Measurement(value: Double(value), unit: UnitDuration.milliseconds)
            .formatted(.measurement(width: .abbreviated))
        case .minutes: Duration.seconds(value * 60).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
        case .days: String(localized: "\(value) days")
        case .percent: (Double(value) / 100).formatted(.percent)
        }
    }
}

/// Who sees the server's settings: administrators, never in the demo.
enum ServerSettingsAccess {
    static func isShown(account: UserAccount?, isDemo: Bool) -> Bool {
        account?.isAdmin == true && !isDemo
    }
}
