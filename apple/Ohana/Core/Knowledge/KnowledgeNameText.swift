import Foundation

/// What a file says by its name alone, for one no device of the family can read (a format nobody reads,
/// a locked PDF, a scan without recognisable text): its name, the name's words, its folders and its tags
/// become the one page of its text, so the search and the assistant still find it, and the family's AI
/// writes its summary from them. A device that can read it later replaces it (a newer reader asks again).
nonisolated enum KnowledgeNameText {
    /// The page for the file at `path` (from the folder's top, "/"-separated) with `tags`.
    static func pages(path: String, tags: [String]) -> [String] {
        let parts = KnowledgePath.parts(path)
        let name = parts.last ?? path
        var lines = [name]
        let words = words(of: name)
        if !words.isEmpty, words != name { lines.append(words) }
        let folders = parts.dropLast()
        if !folders.isEmpty { lines.append(folders.joined(separator: " / ")) }
        let tags = tags.filter { !$0.isEmpty }
        if !tags.isEmpty { lines.append(tags.joined(separator: ", ")) }
        return [lines.joined(separator: "\n")]
    }

    /// "2026-11-13_Anna_Zeugnis.final.pdf" → "2026 11 13 Anna Zeugnis final": the name without its
    /// extension, split where people separate words in file names.
    static func words(of name: String) -> String {
        let stem = (name as NSString).deletingPathExtension
        return stem.split { $0.isWhitespace || "_-.+,;()[]{}".contains($0) }.joined(separator: " ")
    }

    /// Whether a file this device couldn't read is indexed by its name: one whose text couldn't be read,
    /// or of a format no device of the family reads; not one the Mac reads (a Word file on an iPhone).
    static func stands(for reason: KnowledgeIndexer.Unreadable, path: String) -> Bool {
        switch reason {
        case .failed: true
        case .format: !KnowledgeText.readsAnywhere(path)
        }
    }
}
