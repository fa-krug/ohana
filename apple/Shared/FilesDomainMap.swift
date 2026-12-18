import Foundation

/// A place in Finder and Files: which server's family a File Provider domain shows, and for whom.
/// The domain's id is random and says nothing (the push relay sees it), so the app keeps this for
/// its extension.
nonisolated struct FilesDomainRecord: Codable, Equatable, Identifiable, Sendable {
    /// What the extension may do with the place.
    enum State: String, Codable, Sendable {
        /// The account it belongs to is signed in.
        case active
        /// Who is signed in isn't known yet, or is someone else: everything waits, nothing is sent.
        case suspended
        /// To be removed, also what wasn't uploaded (the user said so, or there was nothing): tried
        /// again until it is gone.
        case removing
    }

    /// The File Provider domain's identifier.
    var id: String
    var server: URL
    /// The user whose place it is: another account on the same server doesn't go on with it.
    var account: String
    var familyID: String
    /// The name shown in Finder and Files.
    var name: String
    /// The account edits the family: when that changes, what was refused before is tried again.
    var canEdit: Bool
    /// What the device is called, for the names of conflicting copies.
    var device: String
    var state = State.active

    /// A new domain's id: letters, digits and dashes (no "/" or ":", at most 64).
    static func newID() -> String { UUID().uuidString.lowercased() }
}

/// The records of this device's domains, in the Keychain group the app shares with its extensions
/// (as `SharedConnection`): written by the app (`FilesDomains`), read by the File Provider
/// extension.
nonisolated enum FilesDomainMap {
    static let account = "filesDomains"

    /// What the Keychain said. Unreadable is not empty: places are only removed by what is known.
    enum Reading: Equatable, Sendable {
        case records([FilesDomainRecord])
        case missing
        case unreadable
    }

    static func read() -> Reading { reading(Keychain.read(account)) }

    static func reading(_ item: Keychain.Reading) -> Reading {
        switch item {
        case let .value(text): decode(text).map(Reading.records) ?? .unreadable
        case .missing: .missing
        case .unreadable: .unreadable
        }
    }

    static func record(id: String) -> FilesDomainRecord? {
        guard case let .records(records) = read() else { return nil }
        return records.first { $0.id == id }
    }

    /// Writes the records (none: removes the item); whether they are stored.
    static func save(_ records: [FilesDomainRecord]) -> Bool {
        guard !records.isEmpty else {
            Keychain.delete(account)
            return Keychain.read(account) == .missing
        }
        return encode(records).map { Keychain.save($0, for: account) } ?? false
    }

    static func encode(_ records: [FilesDomainRecord]) -> String? {
        (try? JSONEncoder().encode(records)).flatMap { String(bytes: $0, encoding: .utf8) }
    }

    static func decode(_ text: String) -> [FilesDomainRecord]? {
        try? JSONDecoder().decode([FilesDomainRecord].self, from: Data(text.utf8))
    }
}
