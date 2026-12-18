import Foundation

/// The family's search (`GET /families/{id}/search`) for documents: their text, summary and
/// keywords, which the system doesn't know of a file that isn't on the device.
nonisolated struct FilesSearch: Sendable {
    /// The most answered to one query.
    static let maxResults = 20

    let api: FilesAPI

    /// The files found, the best first. One that is gone meanwhile is left out.
    func files(_ query: String, limit: Int, today: Date = Date()) async throws -> [FilesItem] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        let count = min(max(limit, 1), Self.maxResults)
        let answer: FilesSearchAnswer = try await api.family(
            "/search",
            query: [
                ("q", String(text.prefix(100))), ("today", today.formatted(.iso8601.year().month().day())),
                ("limit", String(count))
            ])
        let hits = answer.results.filter { $0.kind == "knowledge" }.prefix(count)
        return try await withThrowingTaskGroup(of: (Int, FilesItem?).self) { group in
            for (index, hit) in hits.enumerated() {
                group.addTask { (index, try await file(of: hit)) }
            }
            var found: [(Int, FilesItem)] = []
            for try await (index, item) in group {
                if let item, !item.trashed, !item.isFolder { found.append((index, item)) }
            }
            return found.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    private func file(of hit: FilesSearchHit) async throws -> FilesItem? {
        do {
            if let node = hit.nodeId { return try await api.item(node) }
            // A server whose hits don't name the file: the document does.
            let document: FilesSearchDocument = try await api.family("/knowledge/documents/\(hit.id)")
            guard let node = document.document.nodeId else { return nil }
            return try await api.item(node)
        } catch FilesError.notFound {
            return nil
        }
    }
}

nonisolated private struct FilesSearchAnswer: Decodable, Sendable {
    var results: [FilesSearchHit]
}

nonisolated private struct FilesSearchHit: Decodable, Sendable {
    var kind: String
    /// The document's.
    var id: String
    var nodeId: String?
}

nonisolated private struct FilesSearchDocument: Decodable, Sendable {
    var document: Inner

    struct Inner: Decodable, Sendable { var nodeId: String? }
}
