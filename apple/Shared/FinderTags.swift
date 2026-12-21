import Foundation

/// Finder and Files tags: the extended attribute `com.apple.metadata:_kMDItemUserTags`, a binary
/// property list of the tag names.
nonisolated enum FinderTags {
    static let attribute = "com.apple.metadata:_kMDItemUserTags"

    static func encode(_ tags: [String]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: tags, format: .binary, options: 0)
    }

    /// The value with each tag's color: the family's (`tagColors`, by tag), else that of the system's own
    /// color tags ("Red", "Rot"); then `plain` without one (people's names: someone called "Rot" isn't
    /// red); nil without either. What a File Provider item says of its tags (`tagData`).
    static func tagData(_ tags: [String], colors tagColors: [String: TagColor] = [:], plain: [String] = []) -> Data? {
        guard !tags.isEmpty || !plain.isEmpty else { return nil }
        return try? encode(tags.map { tag in
            (tagColors[tag]?.finderNumber ?? colors[tag.lowercased()]).map { "\(tag)\n\($0)" } ?? tag
        } + plain)
    }

    /// `names` trimmed and NFC, without empty ones and those already in `tags` or before them, case
    /// ignored.
    static func names(_ names: [String], besides tags: [String]) -> [String] {
        func key(_ name: String) -> String {
            name.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        var seen = Set(tags.map(key))
        var result: [String] = []
        for name in names {
            let clean = name.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, seen.insert(key(clean)).inserted else { continue }
            result.append(clean)
        }
        return result
    }

    /// Finder's number of each of the system's color tags, by its English and German name.
    private static let colors: [String: Int] = [
        "gray": 1, "grey": 1, "grau": 1, "green": 2, "grün": 2, "purple": 3, "violett": 3, "lila": 3, "blue": 4,
        "blau": 4,
        "yellow": 5, "gelb": 5, "red": 6, "rot": 6, "orange": 7
    ]

    /// Tags as the server takes them (server/lib/knowledge/input.ts `cleanTags`): trimmed, NFC, no
    /// empty ones or duplicates, at most `maxCount` of at most `maxLength` UTF-16 units.
    static func cleaned(_ tags: [String], maxCount: Int = 50, maxLength: Int = 100) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for tag in tags {
            let clean = tag.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, clean.utf16.count <= maxLength, seen.insert(clean).inserted else { continue }
            result.append(clean)
            if result.count == maxCount { break }
        }
        return result
    }

    /// The names in an attribute's value (a tag's colour, "\n6" after its name, left out).
    static func decode(_ data: Data) -> [String] {
        let list = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String] ?? []
        return list.map { $0.split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init) ?? $0 }
    }

    /// The names in what the File Provider system hands over as `tagData`: an archive
    /// `{v: 1, t: [[name, color], …]}`, as iOS and macOS 26 write it, or the attribute's value. Nil for
    /// anything else (it calls the format its own): then the tags mustn't be touched.
    static func names(inTagData data: Data) -> [String]? {
        tags(inTagData: data)?.map(\.name)
    }

    /// The colors among `found` of the tags `tags` (cleaned as `cleaned` does), by tag.
    static func colors(_ found: [(name: String, color: TagColor?)], of tags: [String]) -> [String: TagColor] {
        var result: [String: TagColor] = [:]
        for (name, color) in found {
            let clean = name.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines)
            if let color, tags.contains(clean), result[clean] == nil { result[clean] = color }
        }
        return result
    }

    /// The same with each tag's color (nil: none, or one this version doesn't know).
    static func tags(inTagData data: Data) -> [(name: String, color: TagColor?)]? {
        let plain = try? PropertyListSerialization.propertyList(from: data, format: nil)
        if let list = plain as? [String] {
            return list.map { entry in
                let parts = entry.split(separator: "\n", omittingEmptySubsequences: false)
                let color = parts.count > 1 ? Int(parts[1]).flatMap(TagColor.init(finderNumber:)) : nil
                return (parts.first.map(String.init) ?? entry, color)
            }
        }
        let classes = [NSDictionary.self, NSArray.self, NSString.self, NSNumber.self]
        let archive = try? NSKeyedUnarchiver.unarchivedObject(ofClasses: classes, from: data) as? [String: Any]
        guard let tags = archive?["t"] as? [[Any]] else { return nil }
        let found = tags.compactMap { tag -> (name: String, color: TagColor?)? in
            guard let name = tag.first as? String else { return nil }
            let number = tag.count > 1 ? (tag[1] as? NSNumber)?.intValue : nil
            return (name, number.flatMap(TagColor.init(finderNumber:)))
        }
        return found.count == tags.count ? found : nil
    }

    /// Sets the file's tags (none: removes the attribute).
    static func write(_ tags: [String], to url: URL) throws {
        try url.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw CocoaError(.fileWriteUnknown) }
            if tags.isEmpty {
                if removexattr(path, attribute, 0) != 0, errno != ENOATTR {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                return
            }
            let data = try encode(tags)
            let result = data.withUnsafeBytes { setxattr(path, attribute, $0.baseAddress, data.count, 0, 0) }
            if result != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }

    static func read(_ url: URL) -> [String] {
        url.withUnsafeFileSystemRepresentation { path -> [String] in
            guard let path else { return [] }
            let size = getxattr(path, attribute, nil, 0, 0, 0)
            guard size > 0 else { return [] }
            var data = Data(count: size)
            let read = data.withUnsafeMutableBytes { getxattr(path, attribute, $0.baseAddress, size, 0, 0) }
            return read == size ? decode(data) : []
        }
    }
}

/// A tag's color: Finder's palette, as the server names them (server/lib/knowledge/tag-colors.ts).
nonisolated enum TagColor: String, CaseIterable, Codable, Sendable {
    case gray, green, purple, blue, yellow, red, orange

    /// Its number in a tag's `_kMDItemUserTags` entry ("Name\n6"): 1–7 in Finder's order.
    var finderNumber: Int { Self.allCases.firstIndex(of: self)! + 1 }

    init?(finderNumber: Int) {
        guard (1...Self.allCases.count).contains(finderNumber) else { return nil }
        self = Self.allCases[finderNumber - 1]
    }
}
