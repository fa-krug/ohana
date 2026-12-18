import Foundation

@testable import Ohana

// The routes.
nonisolated extension FakeFiles {
    /// A request as the handlers take it.
    struct Call {
        var method: String
        var parts: [String]
        var query: [String: String]
        var body: Data
        var input: [String: Any] { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:] }
        var limit: Int { Int(query["limit"] ?? "") ?? 200 }
    }

    func route(_ call: Call) -> (Int, Data) {
        if call.method != "GET", !state.canEdit { return error(403, "You can only view this family") }
        switch (call.method, call.parts.first ?? "") {
        case ("GET", "anchor"): return (200, encode(["anchor": "a\(state.change)"]))
        case ("GET", "changes"): return changes(call)
        case ("GET", "lookup"):
            let found = state.nodes.values.filter { $0.hash == call.query["hash"] && $0.trashedWith == nil }
            return found.min { $0.id < $1.id }.map { item($0) } ?? error(404, "File not found")
        case ("GET", "trash"):
            return page(state.nodes.values.filter { $0.trashedWith == $0.id }.sorted { $0.id < $1.id }, call)
        case ("POST", "folders"): return folder(call)
        case ("PUT", "upload"): return upload(call)
        case (_, "items"):
            guard call.parts.count > 1, let node = find(call.parts[1]) else { return error(404, "File not found") }
            return call.method == "GET" ? read(node, call) : change(node, call)
        default: return error(404, "Not found")
        }
    }

    private func page(_ nodes: [Node], _ call: Call) -> (Int, Data) {
        let start = Int(call.query["cursor"] ?? "") ?? 0
        let slice = nodes.dropFirst(start).prefix(call.limit)
        let next: Any = start + call.limit < nodes.count ? "\(start + call.limit)" : NSNull()
        return (200, encode(["items": slice.map(json), "nextCursor": next]))
    }

    private func changes(_ call: Call) -> (Int, Data) {
        guard let since = call.query["since"], since.hasPrefix("a"), let from = Int(since.dropFirst()),
            from <= state.change
        else {
            return error(410, "The files have to be read anew")
        }
        let live = state.nodes.values.filter { $0.change > from }.map { ($0.change, Optional($0), $0.id) }
        let gone = state.deleted.filter { $0.0 > from }.map { ($0.0, Node?.none, $0.1) }
        let all = (live + gone).sorted { $0.0 < $1.0 }
        let part = all.prefix(call.limit), more = all.count > call.limit
        return (
            200,
            encode([
                "items": part.compactMap(\.1).map(json), "deleted": part.filter { $0.1 == nil }.map(\.2),
                "anchor": "a\(more ? part.last!.0 : state.change)", "more": more
            ])
        )
    }

    private func folder(_ call: Call) -> (Int, Data) {
        let name = call.input["name"] as? String ?? ""
        guard let parent = find(call.input["parentId"] as? String ?? "") else { return error(404, "Folder not found") }
        if parent.trashedWith != nil { return error(409, "The folder is in the trash") }
        if let other = taken(name, in: parent.id) { return error(409, "taken", other) }
        return item(state.nodes[add(name, in: parent.id)]!, 201)
    }

    private func upload(_ call: Call) -> (Int, Data) {
        let query = call.query
        guard let parent = find(query["parentId"] ?? "") else { return error(404, "Folder not found") }
        if parent.trashedWith != nil { return error(409, "The folder is in the trash") }
        guard Self.sha(call.body) == query["hash"] else { return error(422, "wrong hash") }
        var name = query["name"] ?? ""
        if let other = taken(name, in: parent.id) {
            guard query["rename"] == "1" else { return error(409, "taken", other) }
            name += " 2"
        }
        let id = add(name, String(bytes: call.body, encoding: .utf8) ?? "", in: parent.id)
        state.nodes[id]?.mtime = Int64(query["mtime"] ?? "") ?? 0
        state.nodes[id]?.tags =
            query["tags"].flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? []
        return (201, encode(["item": json(state.nodes[id]!), "duplicate": false]))
    }

    private func read(_ node: Node, _ call: Call) -> (Int, Data) {
        switch call.parts.count > 2 ? call.parts[2] : "" {
        case "": return item(node)
        case "children":
            guard node.folder else { return error(400, "Not a folder") }
            let children = state.nodes.values.filter { $0.parent == node.id && $0.trashedWith == node.trashedWith }
            return page(children.sorted { $0.name < $1.name }, call)
        case "content":
            let data = state.contents[call.query["version"] ?? node.hash ?? ""]
            return data.map { (200, $0) } ?? error(404, "Version not found")
        default: return error(404, "Not found")
        }
    }

    private func change(_ node: Node, _ call: Call) -> (Int, Data) {
        switch (call.method, call.parts.count > 2 ? call.parts[2] : "") {
        case ("PUT", "content"): return replace(node, call)
        case ("PATCH", ""): return patch(node, call)
        case ("POST", "trash"):
            trash(node.id)
            return item(state.nodes[node.id]!)
        case ("POST", "restore"):
            restore(node.id)
            if let parent = node.parent, state.nodes[parent]?.trashedWith != nil { state.nodes[node.id]?.parent = "r0" }
            return item(state.nodes[node.id]!)
        case ("DELETE", ""):
            guard node.trashedWith != nil else { return error(409, "Only what is in the trash") }
            purge(node.id)
            return (200, encode(["ok": true]))
        default: return error(404, "Not found")
        }
    }

    private func saved(_ node: Node) -> (Int, Data) {
        var node = node
        node.change = bump()
        state.nodes[node.id] = node
        return item(node)
    }

    private func replace(_ node: Node, _ call: Call) -> (Int, Data) {
        let query = call.query
        var node = node
        if node.trashedWith != nil { return error(409, "This is in the trash") }
        guard Self.sha(call.body) == query["hash"] else { return error(422, "wrong hash") }
        guard node.hash == query["base"] || node.hash == query["hash"] else {
            return error(409, "The file changed meanwhile", node)
        }
        store(call.body, in: &node)
        node.mtime = Int64(query["mtime"] ?? "") ?? 0
        return saved(node)
    }

    private func patch(_ node: Node, _ call: Call) -> (Int, Data) {
        let input = call.input
        var node = node
        if node.trashedWith != nil { return error(409, "This is in the trash") }
        guard let parent = find(input["parentId"] as? String ?? node.parent ?? "") else {
            return error(404, "Folder not found")
        }
        if below(node.id).contains(parent.id) { return error(409, "A folder can't be moved into itself") }
        let name = input["name"] as? String ?? node.name
        if let other = taken(name, in: parent.id, but: node.id) { return error(409, "taken", other) }
        node.parent = parent.id
        node.name = name
        node.tags = input["tags"] as? [String] ?? node.tags
        node.mtime = (input["mtime"] as? NSNumber)?.int64Value ?? node.mtime
        return saved(node)
    }
}
