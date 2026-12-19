import Foundation

/// What a file says by its name alone, for one this device can't read (a format nobody reads, a locked
/// PDF, a scan without recognisable text, a Word file on an iPhone): its name, the name's words, its
/// folders and its tags become the one page of its text, so the search and the assistant still find it,
/// and the family's AI writes its summary from them. A device that can read it later replaces it: a
/// newer reader asks again, and a name sent for a format another device reads (`Use.untilRead`) is
/// offered to that device (GET …/unread `reads`), whose text takes its place.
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

    /// How a file this device couldn't read is indexed by its name.
    enum Use: Equatable, Sendable {
        /// For good: its text couldn't be read, or no device of the family reads its format.
        case final
        /// Until a device that reads its format (a Mac and a Word file) sends its text.
        case untilRead
    }

    /// How the name stands in for a file this device couldn't read; nil: left for another device.
    /// `marks`: the server keeps a name standing in apart from text (`FilesPage.byName`); without it a
    /// format a Mac reads is left to a Mac, as its name would stay for good.
    static func use(for reason: KnowledgeIndexer.Unreadable, path: String, marks: Bool) -> Use? {
        switch reason {
        case .failed: .final
        case .format: !KnowledgeText.readsAnywhere(path) ? .final : marks ? .untilRead : nil
        }
    }

    /// Whether a file this device couldn't read is indexed by its name, with a server that doesn't keep
    /// a name apart from text (a linked folder's): not one a Mac reads.
    static func stands(for reason: KnowledgeIndexer.Unreadable, path: String) -> Bool {
        use(for: reason, path: path, marks: false) != nil
    }

    /// The formats this device reads that another device of the family may not (Word and OpenDocument on
    /// the Mac): the unread list offers it the files of those whose text is only their name.
    static var readsBeyondOthers: [String] {
        KnowledgeText.macAttributedExtensions.filter { KnowledgeText.canRead(URL(filePath: "/x.\($0)")) }.sorted()
    }
}
