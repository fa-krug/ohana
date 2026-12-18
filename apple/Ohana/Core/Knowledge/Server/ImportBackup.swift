import Foundation
import Observation

/// Whether the originals this device put in the Trash are safe to delete: once the server backed up both
/// the files and its database (their names and folders) after the last one went. Kept per family on this
/// device; asked with every status Settings → Knowledge loads.
@Observable
final class ImportBackup {
    enum State: Equatable {
        /// Nothing of this device waits (or the server has no backup, which is said elsewhere).
        case none
        case waiting
        /// Everything is backed up now: said once, until the settings close or something new is imported.
        case done
    }

    private nonisolated struct Kept: Codable, Equatable, Sendable {
        /// When the last original went into the Trash, by the server's clock.
        var trashedAt: Date
    }

    private(set) var trashedAt: Date?
    private(set) var state: State = .none

    @ObservationIgnored private let store: KnowledgeKept<Kept>
    @ObservationIgnored private var loaded = false
    /// How far the server's clock is ahead of this device's, in seconds.
    @ObservationIgnored private var offset: TimeInterval = 0
    @ObservationIgnored private var measured = false
    /// The server's clock (nil when it can't be asked).
    @ObservationIgnored private let serverTime: @MainActor () async -> Date?

    init(directory: URL, serverTime: @escaping @MainActor () async -> Date?) {
        store = KnowledgeKept(directory.appending(path: "trashed.json"))
        self.serverTime = serverTime
    }

    /// The rule: the files' and the database's backup are both newer than the last original in the Trash,
    /// and no file waits.
    static func isSafe(_ trashedAt: Date, _ backup: KnowledgeStatusInfo.Backup) -> Bool {
        guard backup.configured, (backup.pending ?? 0) == 0,
              let files = backup.lastAt.flatMap(Date.server),
              let database = backup.databaseAt.flatMap(Date.server) else { return false }
        return files > trashedAt && database > trashedAt
    }

    func load() async {
        guard !loaded else { return }
        let kept = await store.load()
        guard !loaded else { return }
        loaded = true
        if trashedAt == nil { trashedAt = kept?.trashedAt }
    }

    /// An original just went into the Trash.
    func trashed(now: Date = Date()) async {
        await load()
        if !measured, let server = await serverTime() {
            offset = server.timeIntervalSince(now)
            measured = true
        }
        // The server's clock may have been set back since.
        let date = max(trashedAt ?? .distantPast, now.addingTimeInterval(offset))
        trashedAt = date
        state = .none
        await store.save(Kept(trashedAt: date))
    }

    /// What the server says of its backup now.
    func check(_ backup: KnowledgeStatusInfo.Backup?) async {
        await load()
        guard let trashedAt, let backup, backup.configured else {
            if state == .waiting { state = .none }
            return
        }
        guard Self.isSafe(trashedAt, backup) else {
            state = .waiting
            return
        }
        self.trashedAt = nil
        state = .done
        await store.save(nil)
    }

    /// The settings closed: *Backed up* was seen.
    func seen() {
        if state == .done { state = .none }
    }
}

extension FamilyAPI {
    /// The server's clock, from an answer's `Date` header (whole seconds: the second's end).
    func serverTime() async -> Date? {
        guard let (_, response) = try? await client.data(for: client.request(.get, "/api/v1/server")),
              let text = response.value(forHTTPHeaderField: "Date") else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: text)?.addingTimeInterval(1)
    }
}
