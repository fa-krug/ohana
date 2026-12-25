import Foundation

extension DemoServer {
    /// The demo's knowledge base (`demo-knowledge.json`: the documents with their cards and text): the
    /// list with its filters (a tag, a member, pages of `limit`), a document, the tags with their
    /// counts and the status. Their files aren't there (`KnowledgeOriginalSource.demo`).
    static func knowledge(_ request: Request) -> JSONValue? {
        guard let path = request.familyPath, path.hasPrefix("/knowledge/"),
              let file = request.json("knowledge") else { return nil }
        let documents = (file["documents"]?.arrayValue ?? []).map(knowledgeDocument)
            .sorted { knowledgeDay($0) > knowledgeDay($1) }
        switch path.split(separator: "/").dropFirst().map(String.init) {
        case ["documents"]:
            return knowledgeList(documents, request)
        case let parts where parts.count == 2 && parts[0] == "documents":
            return documents.first { $0["id"]?.stringValue == parts[1] }.map { .object(["document": $0]) }
        case ["tags"]:
            return .object(["tags": .array(knowledgeTags(documents))])
        case ["folder"]:
            return .object(["folder": file["folder"] ?? .null])
        case ["status"]:
            let chunks = documents.reduce(0) { $0 + ($1["chunks"]?.arrayValue?.count ?? 0) }
            let ready = JSONValue.number(Double(documents.count))
            return .object([
                "folder": file["folder"] ?? .null,
                "counts": knowledgeCounts(["ready": ready], of: ["pending", "ready", "failed", "missing", "excluded"]),
                "chunks": .number(Double(chunks)), "cards": .bool(true), "working": .number(0),
                "cardCounts": knowledgeCounts(["ready": ready],
                                              of: ["ready", "outdated", "pending", "rewriting", "failed"])
            ])
        default:
            return nil
        }
    }

    /// The search's documents: by name, tags, summary, keywords and text.
    static func knowledgeItems(_ request: Request) -> [DemoSearchItem] {
        (request.json("knowledge")?["documents"]?.arrayValue ?? []).map(knowledgeDocument).map { document in
            let field = { (key: String) in document[key]?.stringValue ?? "" }
            let words = ["tags", "keywords"].flatMap { document[$0]?.arrayValue ?? [] }.compactMap(\.stringValue)
            let text = (document["chunks"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }
            return DemoSearchItem(id: field("id"), title: field("name"), detail: field("path"),
                                  text: words + [field("summary")] + text,
                                  day: knowledgeDay(document))
        }
    }

    private static func knowledgeCounts(_ counts: [String: JSONValue], of names: [String]) -> JSONValue {
        .object(Dictionary(uniqueKeysWithValues: names.map { ($0, counts[$0] ?? .number(0)) }))
    }

    /// A document of the file with what is the same for all of them.
    private static func knowledgeDocument(_ document: JSONValue) -> JSONValue {
        var fields = document.objectValue ?? [:]
        let id = fields["id"]?.stringValue ?? "", pages = fields["chunks"]?.arrayValue ?? []
        fields["folderId"] = .string("demo-folder")
        fields["path"] = fields["path"] ?? fields["name"]
        fields["hash"] = .string(id)
        fields["mtime"] = .number((Day(knowledgeDay(document))?.date.timeIntervalSince1970 ?? 0) * 1000)
        fields["pages"] = .number(Double(Set(pages.compactMap { $0["page"]?.doubleValue }).count))
        fields["status"] = .string("ready")
        fields["cardStatus"] = .string("ready")
        fields["person"] = fields["people"]?.arrayValue?.first ?? .null
        return .object(fields)
    }

    /// The day a document is filed under: the one its name starts with, else its own.
    private static func knowledgeDay(_ document: JSONValue) -> String {
        KnowledgeWording.nameDay(document["name"]?.stringValue ?? "")?.description
            ?? document["docDate"]?.stringValue ?? ""
    }

    private static func knowledgeList(_ documents: [JSONValue], _ request: Request) -> JSONValue? {
        // A viewer has no left-out documents to see, and no inbox brought any.
        if request.query["status"] == "excluded" { return nil }
        var found = request.query["new"] == nil ? documents : []
        if let tag = request.query["tag"], !tag.isEmpty {
            found = found.filter { $0["tags"]?.arrayValue?.contains(.string(tag)) == true }
        }
        if let person = request.query["person"], !person.isEmpty {
            found = found.filter { $0["people"]?.arrayValue?.contains { $0["id"]?.stringValue == person } == true }
        }
        let limit = max(1, request.query["limit"].flatMap { Int($0) } ?? KnowledgeDocumentQuery.pageSize)
        let start = min(max(0, request.query["cursor"].flatMap { Int($0) } ?? 0), found.count)
        let end = min(found.count, start + limit)
        let page = found[start..<end].map { document -> JSONValue in
            .object((document.objectValue ?? [:]).filter { !["facts", "values", "chunks"].contains($0.key) })
        }
        return .object(["documents": .array(page), "nextCursor": end < found.count ? .string(String(end)) : .null])
    }

    /// The most used first, as the server's.
    private static func knowledgeTags(_ documents: [JSONValue]) -> [JSONValue] {
        let tags = documents.flatMap { $0["tags"]?.arrayValue ?? [] }.compactMap(\.stringValue)
        return Dictionary(grouping: tags) { $0 }.mapValues(\.count)
            .sorted { ($1.value, $0.key) < ($0.value, $1.key) }
            .map { .object(["tag": .string($0.key), "count": .number(Double($0.value))]) }
    }
}
