import Foundation
import Observation

/// The server's settings while Administration → Server is open, shared by its pages. A change shows
/// at once (`draft`) and is sent on its own: only what differs from what the server answered last
/// (`saved`). A refusal puts the saved value back and shows the server's reason at the field.
@MainActor
@Observable
final class ServerSettingsStore {
    enum Phase: Equatable {
        case loading
        case loaded
        /// The server has no settings route (404): it's older than this page.
        case tooOld
        case failed(String)
    }

    private(set) var phase = Phase.loading
    private(set) var saved = ServerSettings()
    /// What the page shows: the saved settings with the changes not answered yet.
    private(set) var draft = ServerSettings()
    private(set) var defaults = ServerSettings()
    /// GET /admin/backup; nil from a server without it.
    private(set) var backup: KnowledgeStatusInfo.Backup?
    /// The server's reason by field (`ServerSettingPath.description`).
    private(set) var fieldErrors: [String: String] = [:]
    private(set) var saving = false

    @ObservationIgnored private let client: APIClient
    /// After a change `GET /api/v1/server` tells (the modules, push, holidays): the app asks it again.
    @ObservationIgnored private let serverInfoChanged: () async -> Void
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var showError: (any Error) -> Void

    init(client: APIClient, serverInfoChanged: @escaping () async -> Void = {},
         showError: @escaping (any Error) -> Void = { ErrorBanner.shared.show($0) }) {
        self.client = client
        self.serverInfoChanged = serverInfoChanged
        self.showError = showError
    }

    static let path = "/api/v1/admin/settings"

    func load() async {
        do {
            let answer = try await client.get(Self.path, as: ServerSettingsAnswer.self)
            take(answer.settings)
            defaults = answer.defaults ?? ServerSettings()
            phase = .loaded
        } catch APIError.http(status: 404, message: _) {
            phase = .tooOld
        } catch is CancellationError {
        } catch {
            if phase == .loaded { showError(error) } else { phase = .failed(error.localizedDescription) }
        }
        await loadBackup()
    }

    func loadBackup() async {
        guard phase == .loaded else { return }
        backup = try? await client.get("/api/v1/admin/backup", as: KnowledgeStatusInfo.Backup.self)
    }

    // MARK: Changes

    enum When {
        case now
        /// Once the control rests (a stepper pressed a few times).
        case soon
        /// Only shown: a text field's typing, saved when it's left (`commit()`).
        case later
    }

    /// Changes a value; nil takes it away (null).
    func set(_ path: ServerSettingPath, _ value: JSONValue?, when: When = .now) {
        draft[path] = value
        fieldErrors[path.description] = nil
        switch when {
        case .now: commitNow()
        case .soon: commitSoon()
        case .later: break
        }
    }

    func set(_ path: ServerSettingPath, string: String, when: When = .later) {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        set(path, .string(trimmed), when: when)
    }

    /// For a field that may be empty on the server (the endpoint, the bucket): empty is null.
    func set(_ path: ServerSettingPath, optional string: String, when: When = .later) {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        set(path, trimmed.isEmpty ? nil : .string(trimmed), when: when)
    }

    func set(_ path: ServerSettingPath, int: Int, when: When = .now) {
        set(path, .number(Double(int)), when: when)
    }

    func set(_ path: ServerSettingPath, bool: Bool) {
        set(path, .bool(bool))
    }

    /// Several values at once (an endpoint preset), in one request.
    func set(_ values: [ServerSettingPath: JSONValue?]) {
        for (path, value) in values {
            draft[path] = value
            fieldErrors[path.description] = nil
        }
        commitNow()
    }

    func commitNow() {
        pending?.cancel()
        pending = Task { await commit() }
    }

    private func commitSoon() {
        pending?.cancel()
        pending = Task {
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            await commit()
        }
    }

    /// Sends what changed, but the storage (`saveStorage`). A change made meanwhile goes in the next request.
    func commit() async {
        while saving { try? await Task.sleep(for: .milliseconds(50)) }
        guard let body = ServerSettingsPatch.diff(from: saved, to: withoutStorageEdits(draft)) else { return }
        let sent = draft
        saving = true
        defer { saving = false }
        do {
            let answer: ServerSettingsAnswer = try await client.send(.patch, Self.path, body: body)
            let infoChanged = ServerSettingPath.serverInfo.contains { saved[$0] != answer.settings[$0] }
            let edited = draft != sent
            let storage = storageEdits
            saved = answer.settings
            if !edited { draft = answer.settings.with(storage) }
            if infoChanged { await serverInfoChanged() }
            if edited { await commit() }
        } catch is CancellationError {
        } catch {
            refused(body, error)
            draft = saved.with(storageEdits)
        }
    }

    // MARK: The storage, saved whole

    /// The storage's fields changed and not saved: the server takes the storage only complete.
    var storageChanged: Bool { !storageEdits.isEmpty }

    private var storageEdits: [ServerSettingPath: JSONValue?] {
        var edits: [ServerSettingPath: JSONValue?] = [:]
        for path in ServerSettingPath.storage where draft[path] != saved[path] { edits[path] = draft[path] }
        return edits
    }

    private func withoutStorageEdits(_ settings: ServerSettings) -> ServerSettings {
        var settings = settings
        for path in ServerSettingPath.storage { settings[path] = saved[path] }
        return settings
    }

    /// Saves the storage's fields with a Secret Access Key typed (nil, "": the saved one stays).
    /// False when the server refused it (its reasons at the fields, `ServerSettingPath.storageGroup`).
    func saveStorage(secret: String?) async -> Bool {
        var values = storageEdits.mapValues { $0 ?? .null }
        if let secret, !secret.isEmpty { values[.secretAccessKey] = .string(secret) }
        guard !values.isEmpty else { return true }
        return await sendStorage(ServerSettingsPatch.body(values))
    }

    /// No backup: the storage's address and keys taken away together.
    func turnOffBackup() async -> Bool {
        let off: [ServerSettingPath: JSONValue] = [.endpoint: .null, .bucket: .null, .accessKeyId: .null,
                                                   .secretAccessKey: .string("")]
        return await sendStorage(ServerSettingsPatch.body(off))
    }

    private func sendStorage(_ body: JSONValue) async -> Bool {
        for path in ServerSettingsPatch.paths(of: body) + [.storageGroup] { clearError(path) }
        do {
            try await send(body)
            for path in ServerSettingPath.storage { draft[path] = saved[path] }
            return true
        } catch is CancellationError {
            return false
        } catch {
            refused(body, error)
            return false
        }
    }

    /// Sends a body of its own (a secret, the encryption key); errors are thrown to the caller.
    func send(_ body: JSONValue) async throws {
        let answer: ServerSettingsAnswer = try await client.send(.patch, Self.path, body: body)
        saved = answer.settings
        for path in [ServerSettingPath.hasSecretAccessKey, .hasEncryptionKey, .encryptionKeyId] {
            draft[path] = answer.settings[path]
        }
        await loadBackup()
    }

    /// Tries the storage as the form has it, with a secret typed but not saved.
    func testConnection(secret: String?) async throws -> ServerBackupTest {
        try await client.send(.post, Self.path + "/backup/test", body: ServerSettingsPatch.test(draft, secret: secret))
    }

    /// The server's reasons at their fields ("backup.s3.endpoint: must be …; …"); else the banner.
    private func refused(_ body: JSONValue, _ error: any Error) {
        guard case let .http(400, message?) = error as? APIError else { return showError(error) }
        let sent = Set(ServerSettingsPatch.paths(of: body).map(\.description))
        // A reason may name a group of what was sent ("backup.s3": the storage as a whole).
        let reasons = ServerSettingsPatch.reasons(message).filter { reason in
            sent.contains { $0 == reason.key || $0.hasPrefix(reason.key + ".") }
        }
        guard !reasons.isEmpty else { return showError(error) }
        fieldErrors.merge(reasons) { $1 }
    }

    func error(_ path: ServerSettingPath) -> String? { fieldErrors[path.description] }

    func clearError(_ path: ServerSettingPath) { fieldErrors[path.description] = nil }

    private func take(_ settings: ServerSettings) {
        saved = settings
        draft = settings
        fieldErrors = [:]
    }
}
