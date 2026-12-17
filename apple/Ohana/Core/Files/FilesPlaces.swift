import FileProvider
import Foundation
import os

/// Who is signed in where, on which device.
nonisolated struct FilesOwner: Equatable, Sendable {
    var server: URL
    /// The user's id.
    var account: String
    var device: String
}

/// A family of the account, as its place needs it.
nonisolated struct FilesFamily: Equatable, Sendable {
    var id: String
    var name: String
    var canEdit: Bool
}

/// Changes that weren't uploaded when a place was removed: the Mac keeps them in a folder.
nonisolated struct FilesPreserved: Codable, Equatable, Identifiable, Sendable {
    var name: String
    var url: URL
    var id: URL { url }
}

/// What has to happen so that the device's domains match the account's families.
nonisolated struct FilesDomainPlan: Equatable, Sendable {
    /// The account's places afterwards.
    var records: [FilesDomainRecord] = []
    /// New places, and those with another name (adding one that exists renames it).
    var add: [FilesDomainRecord] = []
    /// Places whose files can be changed now, or no longer.
    var roleChanged: [String] = []

    /// Whether a record is the place of one of the account's families.
    static func isOwn(_ record: FilesDomainRecord, _ owner: FilesOwner, _ families: [FilesFamily]) -> Bool {
        record.state != .removing && record.server == owner.server && record.account == owner.account
            && families.contains { $0.id == record.familyID }
    }

    /// `records`: the account's own (`isOwn`); `existing`: the domains the system has, id → name.
    static func make(
        records: [FilesDomainRecord], existing: [String: String], owner: FilesOwner, families: [FilesFamily],
        newID: () -> String = FilesDomainRecord.newID
    ) -> FilesDomainPlan {
        var plan = FilesDomainPlan()
        // Places that stay although they aren't the account's keep their names.
        let own = Set(records.map(\.id))
        var names = Set(existing.filter { !own.contains($0.key) }.map { $0.value.lowercased() })
        for family in families {
            let old = records.first { $0.familyID == family.id }
            let record = FilesDomainRecord(
                id: old?.id ?? newID(), server: owner.server, account: owner.account, familyID: family.id,
                name: unique(displayName(family.name), in: &names), canEdit: family.canEdit, device: owner.device)
            plan.records.append(record)
            if existing[record.id] != record.name { plan.add.append(record) }
            if let old, old.canEdit != record.canEdit, existing[record.id] != nil { plan.roleChanged.append(record.id) }
        }
        return plan
    }

    /// The family's name as a folder's.
    static func displayName(_ name: String) -> String {
        let clean = String(name.map { "/\\:".contains($0) || $0.isNewline ? "-" : $0 })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? "Ohana" : clean
    }

    /// Two families of one name can't share a folder.
    private static func unique(_ name: String, in taken: inout Set<String>) -> String {
        var candidate = name
        var number = 2
        while !taken.insert(candidate.lowercased()).inserted {
            candidate = "\(name) \(number)"
            number += 1
        }
        return candidate
    }
}

/// The device's places for the families' files: adds them, and removes one only when it is known
/// whose it is and what that loses. The rules, apart from the framework (`FilesPlatform`).
nonisolated struct FilesPlaces: Sendable {
    struct Result: Equatable, Sendable {
        /// The account's places.
        var records: [FilesDomainRecord] = []
        var turnedOff: Set<String> = []
        var preserved: [FilesPreserved] = []
        /// Places that should go, but hold changes that weren't uploaded: the user is asked.
        var unsynced: [FilesDomainRecord] = []
    }

    private enum Cleared {
        case gone(FilesPreserved?)
        case unsynced
        case failed
    }

    private static let log = Logger(subsystem: "de.fa-krug.Ohana", category: "files")

    let platform: any FilesPlatform
    /// How long changes get to reach the server, in seconds.
    var patience: Double = 8

    /// Nil when it can't be said: then nothing is added or removed.
    private func stored() -> (records: [FilesDomainRecord], known: Bool)? {
        switch platform.readRecords() {
        case let .records(records): (records, true)
        case .missing: ([], false)
        case .unreadable: nil
        }
    }

    // MARK: Signed in

    /// Brings the places in line with the account's families. Those of another account or server, and
    /// of a family the account left, go when that loses nothing; nil when nothing could be done.
    func apply(_ owner: FilesOwner, families: [FilesFamily]) async -> Result? {
        // The extension works with what the Keychain says; without it a place would show nothing.
        guard platform.connectedServer() == owner.server, let (stored, known) = stored(),
            let before = await domains()
        else { return nil }
        var existing = Dictionary(before.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        var result = Result()
        let own = stored.filter { FilesDomainPlan.isOwn($0, owner, families) }
        var others = stored.filter { !FilesDomainPlan.isOwn($0, owner, families) }
        if known {
            // Places nobody has a record of can't go on. Without any records it may be those that are lost.
            let ids = Set(stored.map(\.id))
            others += before.filter { !ids.contains($0.id) }.map { lost($0, owner) }
        }
        var kept: [FilesDomainRecord] = []
        for record in others {
            switch await clear(record, existing: existing) {
            case let .gone(preserved):
                existing[record.id] = nil
                if let preserved { result.preserved.append(preserved) }
            case .unsynced:
                kept.append(waiting(record))
                result.unsynced.append(record)
            case .failed:
                kept.append(waiting(record))
            }
        }
        let plan = FilesDomainPlan.make(records: own, existing: existing, owner: owner, families: families)
        // First: the extension may be started as soon as its domain is there.
        if plan.records + kept != stored, !platform.saveRecords(plan.records + kept) {
            Self.log.error("Can't keep the places' records")
            return nil
        }
        result.records = plan.records
        for record in plan.add where await !add(record) { result.records.removeAll { $0.id == record.id } }
        result.turnedOff = turnedOff(await domains() ?? before)
        for record in result.records {
            // Signed in again, or online again.
            let changed = plan.roleChanged.contains(record.id)
            platform.resolve(
                Self.waitingCodes + [.notAuthenticated] + (changed ? [.cannotSynchronize] : []), id: record.id)
            platform.signal(id: record.id)
        }
        return result
    }

    /// The errors changes wait because of until someone says they're over.
    static let waitingCodes: [NSFileProviderError.Code] = [.serverUnreachable, .insufficientQuota]

    /// The places as they are, changing nothing.
    func current() async -> Result? {
        guard let server = platform.connectedServer(), let (stored, _) = stored(), let domains = await domains() else {
            return nil
        }
        let ids = Set(domains.map(\.id))
        return Result(
            records: stored.filter { $0.server == server && $0.state == .active && ids.contains($0.id) },
            turnedOff: turnedOff(domains))
    }

    /// Before another token takes effect: until it is known whose it is, the places send nothing.
    func suspend() {
        guard let (stored, _) = stored(), stored.contains(where: { $0.state == .active }) else { return }
        if !platform.saveRecords(stored.map(waiting)) { Self.log.error("Can't suspend the places") }
    }

    // MARK: Removing

    /// Gives changes on their way some time; the places that still hold some, where removing one
    /// would delete them.
    func unsynced() async -> [FilesDomainRecord] {
        guard let (stored, _) = stored(), let domains = await domains() else { return [] }
        let ids = Set(domains.map(\.id))
        let uploaded = await withTaskGroup(of: (String, Bool).self) { group in
            for record in stored where ids.contains(record.id) {
                group.addTask { (record.id, await isUploaded(record.id)) }
            }
            var done = Set<String>()
            for await (id, all) in group where all { done.insert(id) }
            return done
        }
        guard !platform.keepsUnsynced else { return [] }
        return stored.filter { ids.contains($0.id) && !uploaded.contains($0.id) }
    }

    /// Removes places (nil: all) with what they hold: the user said so, or there is nothing. One that
    /// can't be removed now is tried again (`resume`, `apply`).
    func remove(_ ids: Set<String>? = nil) async -> Result {
        guard let (stored, _) = stored() else { return Result() }
        let marked = stored.map { record in
            var record = record
            if ids?.contains(record.id) ?? true { record.state = .removing }
            return record
        }
        if marked != stored { _ = platform.saveRecords(marked) }
        return await resume()
    }

    /// Goes on with removals that were decided but not done (the app ended, the system refused).
    func resume() async -> Result {
        guard let (stored, _) = stored(), stored.contains(where: { $0.state == .removing }),
            let domains = await domains()
        else { return Result() }
        let existing = Dictionary(domains.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        var result = Result()
        var kept: [FilesDomainRecord] = []
        for record in stored {
            guard record.state == .removing, case let .gone(preserved) = await clear(record, existing: existing) else {
                kept.append(record)
                continue
            }
            if let preserved { result.preserved.append(preserved) }
        }
        _ = platform.saveRecords(kept)
        return result
    }

    private func clear(_ record: FilesDomainRecord, existing: [String: String]) async -> Cleared {
        guard existing[record.id] != nil else { return .gone(nil) }
        if !platform.keepsUnsynced, record.state != .removing, await !isUploaded(record.id) { return .unsynced }
        do {
            let url = try await platform.remove(id: record.id, name: record.name)
            return .gone(url.map { FilesPreserved(name: record.name, url: $0) })
        } catch {
            Self.log.error("Can't remove a place: \(error.localizedDescription, privacy: .public)")
            return .failed
        }
    }

    private func isUploaded(_ id: String) async -> Bool {
        do {
            try await platform.waitForUploads(id: id, within: patience)
            return true
        } catch {
            Self.log.error("Changes may be waiting: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    // MARK: Parts

    private func waiting(_ record: FilesDomainRecord) -> FilesDomainRecord {
        var record = record
        if record.state == .active { record.state = .suspended }
        return record
    }

    private func lost(_ domain: FilesDomainInfo, _ owner: FilesOwner) -> FilesDomainRecord {
        FilesDomainRecord(
            id: domain.id, server: owner.server, account: "", familyID: "", name: domain.name, canEdit: false,
            device: owner.device, state: .suspended)
    }

    private func domains() async -> [FilesDomainInfo]? {
        do {
            return try await platform.domains()
        } catch {
            Self.log.error("No File Provider domains: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func add(_ record: FilesDomainRecord) async -> Bool {
        do {
            try await platform.add(id: record.id, name: record.name)
            return true
        } catch {
            Self.log.error("Can't add a place: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func turnedOff(_ domains: [FilesDomainInfo]) -> Set<String> {
        Set(domains.filter { !$0.enabled }.map(\.id))
    }
}
