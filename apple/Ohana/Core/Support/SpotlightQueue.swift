import Foundation

/// The order of one Spotlight index's work (`RecipeSpotlight`, `KnowledgeSpotlight`): each piece runs
/// after the one before it, and what newer work replaced doesn't write any more.
final class SpotlightQueue {
    /// Bumped by work that supersedes the work before it: what is still loading then doesn't write.
    private var generation = 0
    private var last: Task<Void, Never>?
    /// The revision last seen per family.
    private var revisions: [String: Int] = [:]

    /// Runs `work` after the work before it; `isCurrent` says no newer work replaced it meanwhile.
    /// Work that `supersedes` (a sync of everything, emptying the index) replaces all work before it;
    /// a family's update replaces nothing (it runs after a sync already queued).
    func enqueue(supersedes: Bool = true,
                 _ work: @escaping (_ isCurrent: @escaping () -> Bool) async -> Void) {
        if supersedes { generation += 1 }
        let mine = generation
        let previous = last
        last = Task { [weak self] in
            await previous?.value
            await work { self?.generation == mine }
        }
    }

    /// A family's update: what `load` brings (nil: the server didn't answer) goes to `write`, unless
    /// newer work replaced it meanwhile.
    func update<Entries: Sendable>(_ load: @escaping () async -> Entries?,
                                   write: @escaping (Entries) async -> Void) {
        enqueue(supersedes: false) { isCurrent in
            guard let entries = await load(), isCurrent() else { return }
            await write(entries)
        }
    }

    /// Notes the family's `revision`; whether it changed since the one seen before. The first one only
    /// counts as the starting point (a sync indexed it).
    func isChange(_ revision: Int, of familyID: String) -> Bool {
        let previous = revisions.updateValue(revision, forKey: familyID)
        return previous != nil && previous != revision
    }

    func hasSeen(_ familyID: String) -> Bool { revisions[familyID] != nil }
}
