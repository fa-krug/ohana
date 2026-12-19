import Foundation

/// Pages, Numbers and Keynote documents. They come in two forms: a package (a folder that shows as one
/// file, iCloud Drive's usual one: `Index.zip` with the document's `.iwa` files, `Data/`, `Metadata/`,
/// the previews) or a single file (one zip of the same, `Index/` unpacked). The server keeps files,
/// so a package goes there as its single file (`singleFile`), which the apps open as the same document.
nonisolated enum IWorkDocument {
    static let extensions: Set<String> = ["pages", "numbers", "key"]

    static func isIWork(_ name: String) -> Bool {
        extensions.contains((name as NSString).pathExtension.lowercased())
    }

    /// A package as the import sees it: the size of everything in it together and the newest date of
    /// anything in it (the folder's too), in ms since 1970. Any change to it changes one of them.
    struct Print: Equatable, Sendable {
        var size: Int64
        var mtime: Int64
    }

    /// Nil when the package can't be listed.
    static func print(of package: URL) -> Print? {
        let folder = try? package.resourceValues(forKeys: [.contentModificationDateKey])
        guard let items = contents(of: package) else { return nil }
        var print = Print(size: 0, mtime: KnowledgeWalker.milliseconds(folder?.contentModificationDate))
        for item in items {
            print.size += item.size
            print.mtime = max(print.mtime, item.mtime)
        }
        return print
    }

    /// The package's files and folders, by their path in it ("/"-separated); not hidden ones nor links.
    private struct Item {
        var path: String
        var url: URL
        var isFolder: Bool
        var size: Int64
        var mtime: Int64
        var modified: Date
    }

    private static func contents(of package: URL) -> [Item]? {
        var items: [Item] = []
        func visit(_ folder: URL, _ parts: [String]) -> Bool {
            let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
                                          .contentModificationDateKey]
            guard parts.count < 16,
                  let names = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)
            else { return false }
            for url in names where !url.lastPathComponent.hasPrefix(".") {
                guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isSymbolicLink != true else {
                    continue
                }
                let path = (parts + [url.lastPathComponent]).joined(separator: "/")
                let modified = values.contentModificationDate ?? Date(timeIntervalSince1970: 0)
                if values.isDirectory == true {
                    items.append(Item(path: path, url: url, isFolder: true, size: 0,
                                      mtime: KnowledgeWalker.milliseconds(modified), modified: modified))
                    guard visit(url, parts + [url.lastPathComponent]) else { return false }
                } else if values.isRegularFile == true {
                    items.append(Item(path: path, url: url, isFolder: false, size: Int64(values.fileSize ?? 0),
                                      mtime: KnowledgeWalker.milliseconds(modified), modified: modified))
                }
            }
            return true
        }
        return visit(package, []) ? items : nil
    }

    // MARK: Single file

    enum Failure: Error {
        case unreadable
    }

    /// Writes the package as its single file to `target`: every file in it but `Index.zip`, whose
    /// entries take its place, by path. The same package makes the same bytes.
    static func singleFile(from package: URL, to target: URL) throws {
        guard let items = contents(of: package) else { throw Failure.unreadable }
        var entries: [(name: String, write: (inout ZipWriter) throws -> Void)] = []
        for item in items where !item.isFolder {
            if item.path == "Index.zip" {
                guard let index = ZipReader(try Data(contentsOf: item.url, options: .mappedIfSafe)) else {
                    throw Failure.unreadable
                }
                for entry in index.entries where !entry.isFolder {
                    entries.append((entry.name, { writer in
                        guard let contents = index.contents(of: entry) else { throw Failure.unreadable }
                        try writer.add(entry.name, contents, time: entry.time, date: entry.date)
                    }))
                }
            } else {
                entries.append((item.path, { writer in
                    let contents = try Data(contentsOf: item.url, options: .mappedIfSafe)
                    try writer.add(item.path, contents, modified: item.modified)
                }))
            }
        }
        var writer = try ZipWriter(creating: target)
        for entry in entries.sorted(by: { $0.name < $1.name }) {
            try entry.write(&writer)
        }
        try writer.finish()
    }

    // MARK: Text

    /// The document's text: Pages' body and text boxes, Keynote's slides and notes, Numbers' tables'
    /// strings (no numbers), as one page. A package or a single file; nil when it isn't a document
    /// this reads (one from before 2013, a broken one).
    static func text(of url: URL) -> String? {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
        guard let archives = values?.isDirectory == true ? archives(inPackage: url) : archives(inFile: url),
              !archives.isEmpty else { return nil }
        var texts: [String] = []
        var readable = false
        for archive in archives.sorted(by: { order($0.name, $1.name) }) {
            guard let found = IWorkArchive.texts(archive.data) else { continue }
            readable = true
            texts += found.map(cleaned).filter { !$0.isEmpty }
        }
        return readable ? texts.joined(separator: "\n\n") : nil
    }

    private static func archives(inPackage package: URL) -> [(name: String, data: Data)]? {
        var archives: [(name: String, data: Data)] = []
        let index = package.appending(path: "Index.zip", directoryHint: .notDirectory)
        if let data = try? Data(contentsOf: index, options: .mappedIfSafe) {
            guard let zip = ZipReader(data) else { return nil }
            archives += entries(zip)
        }
        // A package may hold them unpacked too.
        let folder = package.appending(path: "Index", directoryHint: .isDirectory)
        for item in contents(of: folder) ?? [] where item.path.hasSuffix(".iwa") {
            if let data = try? Data(contentsOf: item.url) { archives.append(("Index/" + item.path, data)) }
        }
        return archives
    }

    private static func archives(inFile file: URL) -> [(name: String, data: Data)]? {
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe), let zip = ZipReader(data) else {
            return nil
        }
        return entries(zip)
    }

    private static func entries(_ zip: ZipReader) -> [(name: String, data: Data)] {
        zip.entries.filter { $0.name.hasPrefix("Index/") && $0.name.hasSuffix(".iwa") }.compactMap { entry in
            zip.contents(of: entry).map { (entry.name, $0) }
        }
    }

    /// The document first, then the rest as people number them (Slide-2 before Slide-10).
    private static func order(_ first: String, _ second: String) -> Bool {
        let document = "Index/Document.iwa"
        if first == document || second == document { return first == document && second != document }
        return first.localizedStandardCompare(second) == .orderedAscending
    }

    /// Without the marks iWork keeps in its text (U+FFFC where a picture or a field sits, its own line
    /// and page breaks), at most one empty line in a row.
    static func cleaned(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0xFFFC: continue
            case 0x2028, 0x2029, 0x0D, 0x0B, 0x0C, 0x04, 0x05: scalars.append("\n")
            case 0x09, 0x0A: scalars.append(scalar)
            case 0..<0x20: continue
            default: scalars.append(scalar)
            }
        }
        return String(scalars)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: "\n")
            .replacing(/\n{3,}/, with: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
