import Foundation
import Synchronization

/// What was emptied out of this device's Trash. The family's trash is everyone's: the server keeps a
/// file there for 30 days, or until an editor deletes it for good in Ohana, whoever empties their
/// Trash meanwhile. Here it just isn't shown again, unless it changes (restored, put in the trash
/// another time).
nonisolated final class FilesDismissed: Sendable {
    /// Item id → its version when it was dismissed.
    private let items: Mutex<[String: String]>
    private let save: @Sendable ([String: String]) -> Void

    init(_ items: [String: String] = [:], save: @escaping @Sendable ([String: String]) -> Void = { _ in }) {
        self.items = Mutex(items)
        self.save = save
    }

    /// Those of a domain, kept in the extension's defaults.
    convenience init(domain: String) {
        let key = "dismissed.\(domain)"
        self.init(UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]) {
            UserDefaults.standard.set($0.isEmpty ? nil : $0, forKey: key)
        }
    }

    func add(_ item: FilesItem) { change { $0[item.id] = item.version } }

    /// Gone on the server.
    func forget(_ ids: [String]) { change { items in ids.forEach { items[$0] = nil } } }

    /// Whether this device leaves the item out: dismissed as it is, or in the trash with a folder that
    /// was. One that changed since is forgotten, so ask for a folder before what is in it (as the
    /// server lists them).
    func hides(_ item: FilesItem) -> Bool {
        let (own, above) = items.withLock { items in
            (items[item.id], item.trashedWith.map { items[$0] != nil } ?? false)
        }
        if item.trashed, own == item.version { return true }
        if own != nil { forget([item.id]) }
        return item.trashed && above && item.trashedWith != item.id
    }

    private func change(_ work: (inout [String: String]) -> Void) {
        let changed: [String: String]? = items.withLock { items in
            let before = items
            work(&items)
            return items == before ? nil : items
        }
        if let changed { save(changed) }
    }
}
