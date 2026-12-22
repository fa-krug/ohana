import Foundation

// What the routes of the family's files take and answer (`FilesAPI`).

/// A file of the family, or its root, as every route answers it. The family's files have no folders:
/// every file is in the root (what folders a file came from are its tags).
nonisolated struct FilesItem: Decodable, Equatable, Identifiable, Sendable {
    nonisolated enum Kind: String, Decodable, Sendable {
        /// Only the root.
        case folder
        case file
    }

    var id: String
    /// The root's id; nil only for the root itself.
    var parentId: String?
    var kind: Kind
    /// NFC; may be empty for the root.
    var name: String
    /// The name (the server keeps no folders).
    var path: String
    /// SHA-256 of the contents, lowercase hex: the content's version. Nil for the root.
    var hash: String?
    var size: Int64
    /// Modification date, in ms since 1970.
    var mtime: Int64
    var createdAt: Date?
    var tags: [String]
    /// The family's colors of those of `tags` that have one (unknown colors left out).
    var tagColors: [String: TagColor] = [:]
    /// Whose it is: its document's people, in order. Nil from a server that doesn't say: then Finder shows
    /// only the tags.
    var people: [FilesPerson]?
    /// In the trash.
    var trashed: Bool
    /// When it was put in the trash; nil outside it, and from a server that doesn't say.
    var trashedAt: Date?
    /// Brought by an inbox, no editor has looked yet.
    var isNew: Bool
    /// Its document in the knowledge base.
    var documentId: String?
    /// Left out of the knowledge base.
    var excluded: Bool
    /// The account may change it (editors).
    var canEdit: Bool
    /// Changes with the metadata.
    var version: String

    /// The family's root, which holds every file.
    var isRoot: Bool { parentId == nil }
    var modified: Date { Date(timeIntervalSince1970: Double(mtime) / 1000) }

    private enum CodingKeys: String, CodingKey {
        case id, parentId, kind, name, path, hash, size, mtime, createdAt, tags, tagColors, people, trashed, trashedAt,
            isNew, documentId, excluded, canEdit, version
    }

    init(
        id: String, parentId: String?, kind: Kind, name: String, path: String = "", hash: String? = nil,
        size: Int64 = 0, mtime: Int64 = 0, createdAt: Date? = nil, tags: [String] = [],
        tagColors: [String: TagColor] = [:], people: [FilesPerson]? = nil,
        trashed: Bool = false, trashedAt: Date? = nil, isNew: Bool = false, documentId: String? = nil,
        excluded: Bool = false, canEdit: Bool = true, version: String = ""
    ) {
        self.id = id
        self.parentId = parentId
        self.kind = kind
        self.name = name
        self.path = path
        self.hash = hash
        self.size = size
        self.mtime = mtime
        self.createdAt = createdAt
        self.tags = tags
        self.tagColors = tagColors
        self.people = people
        self.trashed = trashed
        self.trashedAt = trashedAt
        self.isNew = isNew
        self.documentId = documentId
        self.excluded = excluded
        self.canEdit = canEdit
        self.version = version
    }

    /// Strict about what an item can't do without (id, name), lenient about the rest: a kind it
    /// doesn't know (or none) is the root's without a parent, else a file's. Without `canEdit` it is
    /// read-only.
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        parentId = try values.decodeIfPresent(String.self, forKey: .parentId)
        kind = (try? values.decodeIfPresent(Kind.self, forKey: .kind)) ?? (parentId == nil ? .folder : .file)
        name = try values.decode(String.self, forKey: .name)
        path = (try? values.decodeIfPresent(String.self, forKey: .path)) ?? ""
        hash = try values.decodeIfPresent(String.self, forKey: .hash)
        size = (try? values.decodeIfPresent(Int64.self, forKey: .size)) ?? 0
        mtime = (try? values.decodeIfPresent(Double.self, forKey: .mtime)).map { Int64($0) } ?? 0
        createdAt = FilesDate.decode(values, .createdAt)
        tags = (try? values.decodeIfPresent([String].self, forKey: .tags)) ?? []
        let colors = (try? values.decodeIfPresent([String: String].self, forKey: .tagColors)) ?? [:]
        tagColors = colors.compactMapValues(TagColor.init(rawValue:))
        people = try? values.decodeIfPresent([FilesPerson].self, forKey: .people)
        trashed = (try? values.decodeIfPresent(Bool.self, forKey: .trashed)) ?? false
        trashedAt = FilesDate.decode(values, .trashedAt)
        isNew = (try? values.decodeIfPresent(Bool.self, forKey: .isNew)) ?? false
        documentId = try? values.decodeIfPresent(String.self, forKey: .documentId)
        excluded = (try? values.decodeIfPresent(Bool.self, forKey: .excluded)) ?? false
        canEdit = (try? values.decodeIfPresent(Bool.self, forKey: .canEdit)) ?? false
        version = (try? values.decodeIfPresent(String.self, forKey: .version)) ?? ""
    }
}

/// A family member a file is of (an account or a person).
nonisolated struct FilesPerson: Decodable, Equatable, Sendable {
    var id: String
    var name: String
}

nonisolated extension FilesItem {
    /// Its people's names as Finder shows them after the tags: those that aren't a tag already (case
    /// ignored), each once.
    var peopleTags: [String] { FinderTags.names(people?.map(\.name) ?? [], besides: tags) }

    /// What Finder and Files show as its tags: the tags, then its people's names.
    var finderTags: [String] { tags + peopleTags }
}

/// A date as the server writes it: ISO 8601 text, or ms since 1970.
nonisolated enum FilesDate {
    static func decode<Key: CodingKey>(_ container: KeyedDecodingContainer<Key>, _ key: Key) -> Date? {
        if let text = try? container.decodeIfPresent(String.self, forKey: key) { return parse(text) }
        if let time = try? container.decodeIfPresent(Double.self, forKey: key) {
            return Date(timeIntervalSince1970: time / 1000)
        }
        return nil
    }

    static func parse(_ text: String) -> Date? {
        (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(text, strategy: .iso8601))
    }

    /// In ms since 1970, not before (the server takes none).
    static func milliseconds(_ date: Date) -> Int64 {
        max(0, Int64((date.timeIntervalSince1970 * 1000).rounded(.down)))
    }
}

/// A page of the root's files, or of the trash.
nonisolated struct FilesPage: Decodable, Equatable, Sendable {
    var items: [FilesItem]
    /// Nil on the last page.
    var nextCursor: String?
    /// GET …/unread: the server takes a name standing in for a text (`FilesTextUpload.byName`); nil from
    /// an older one.
    var byName: Bool?
}

/// What changed since an anchor.
nonisolated struct FilesChanges: Decodable, Equatable, Sendable {
    var items: [FilesItem]
    /// Gone for good.
    var deleted: [String]
    /// Where the next call goes on.
    var anchor: String
    /// There is more after `anchor` already.
    var more: Bool

    private enum CodingKeys: String, CodingKey { case items, deleted, anchor, more }

    init(items: [FilesItem], deleted: [String], anchor: String, more: Bool) {
        self.items = items
        self.deleted = deleted
        self.anchor = anchor
        self.more = more
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        items = try values.decode([FilesItem].self, forKey: .items)
        deleted = try values.decodeIfPresent([String].self, forKey: .deleted) ?? []
        anchor = try values.decode(String.self, forKey: .anchor)
        more = try values.decodeIfPresent(Bool.self, forKey: .more) ?? false
    }
}

/// The contents a file has or had.
nonisolated struct FilesVersion: Decodable, Equatable, Identifiable, Sendable {
    /// Who brought a version, by the family's name for them.
    nonisolated struct Author: Decodable, Equatable, Sendable {
        var id: String
        var name: String
    }

    var hash: String
    var size: Int64
    var mtime: Int64
    /// When these contents came; nil when that isn't known (also from an older server).
    var writtenAt: Date?
    /// Nil when that isn't known, or they aren't in the family any more.
    var author: Author?
    /// When another content took its place; nil for the one the file has.
    var replacedAt: Date?

    var id: String { hash }
    /// When it came, else the file's own date.
    var date: Date { writtenAt ?? Date(timeIntervalSince1970: Double(mtime) / 1000) }

    private enum CodingKeys: String, CodingKey { case hash, size, mtime, writtenAt, author, replacedAt }

    init(hash: String, size: Int64, mtime: Int64) {
        self.hash = hash
        self.size = size
        self.mtime = mtime
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        hash = try values.decode(String.self, forKey: .hash)
        size = (try? values.decodeIfPresent(Int64.self, forKey: .size)) ?? 0
        mtime = (try? values.decodeIfPresent(Double.self, forKey: .mtime)).map { Int64($0) } ?? 0
        writtenAt = FilesDate.decode(values, .writtenAt)
        author = try? values.decodeIfPresent(Author.self, forKey: .author)
        replacedAt = FilesDate.decode(values, .replacedAt)
    }
}

/// A file's contents now and before, the latest first.
nonisolated struct FilesHistory: Decodable, Equatable, Sendable {
    /// Nil from a server that tells only the earlier ones.
    var current: FilesVersion?
    var versions: [FilesVersion]
}

/// A file to upload (`FilesAPI.upload`): always into the root.
nonisolated struct FilesUpload: Equatable, Sendable {
    var name: String
    /// SHA-256 of the bytes, lowercase hex.
    var hash: String
    /// In ms since 1970.
    var mtime: Int64
    var tags: [String] = []
    /// Tags and people's names in one, as Finder shows them: a newer server makes the members named the
    /// file's people and the rest its tags (a duplicate stays as it is); an older one reads `tags`, the
    /// same list (`setFinderTags`).
    var finderTags: [String]?
    /// The user chose whose it is: exactly the members among `finderTags`, also nobody; the server's
    /// summary no longer guesses (an older server does).
    var peopleEdited = false
    /// The colors Finder gave the tags: the server takes them for tags the family hasn't colored.
    var tagColors: [String: TagColor] = [:]
    /// Where the device has it ("Insurance/Car"): the server adds its folders' names to the tags, and
    /// with `source` folder the linked folder's document at this path and `name` is the file's.
    var folder: String?
    /// A file with the same contents answers instead of being stored twice.
    var ifNew = false
    /// A taken name gets a number (else: `FilesError.conflict`).
    var rename = false
    /// Where it comes from; nil: just a new file.
    var source: Source?

    nonisolated enum Source: String, Sendable {
        /// An inbox folder: marked *New*.
        case inbox
        /// The family's linked knowledge folder, which moves to the server: its document at
        /// `folder` + `name` becomes this file's (the folders become tags).
        case folder
    }

    /// `tags` and `finderTags` both: people's names among them become the file's people where the
    /// server can tell, else tags as before.
    mutating func setFinderTags(_ names: [String]) {
        tags = names
        finderTags = names
    }
}

/// New contents for a file (`FilesAPI.replaceContent`).
nonisolated struct FilesReplacement: Equatable, Sendable {
    /// The hash of the contents they take the place of; others by now are a conflict.
    var base: String
    var hash: String
    /// In ms since 1970.
    var mtime: Int64
}

nonisolated struct FilesUploadResult: Decodable, Equatable, Sendable {
    var item: FilesItem
    /// The family had the contents already (`ifNew`): `item` is that file, nothing was stored.
    var duplicate: Bool

    private enum CodingKeys: String, CodingKey { case item, duplicate }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        item = try values.decode(FilesItem.self, forKey: .item)
        duplicate = try values.decodeIfPresent(Bool.self, forKey: .duplicate) ?? false
    }
}

/// What to change about an item; nil fields stay.
nonisolated struct FilesPatch: Encodable, Equatable, Sendable {
    var name: String?
    var tags: [String]?
    var mtime: Int64?
    /// An editor looked at it: no longer *New*.
    var reviewed: Bool?
    /// Tags and people's names in one, as Finder shows them (`FilesItem.finderTags`): the server keeps
    /// the people named, adds the members named, and the rest are the tags. Never with `tags`.
    var finderTags: [String]?
    /// The colors Finder gave the tags: the server takes them for tags the family hasn't colored.
    var tagColors: [String: TagColor]?

    var isEmpty: Bool { self == FilesPatch() }
}

/// A file's text as a device read it, page by page (`PUT …/text`).
nonisolated struct FilesTextUpload: Encodable, Equatable, Sendable {
    /// The contents it was read from; another hash by now is a conflict.
    var hash: String
    /// The version of the reader (`KnowledgeText.readerVersion`).
    var reader: Int
    var pages: [String]
    var reread: Bool?
    var scansChecked: Bool?
    /// The pages are the file's name and tags, until a device that reads it sends its text.
    var byName: Bool?
}

/// The document the text went to.
nonisolated struct FilesTextResult: Decodable, Equatable, Sendable {
    var id: String
    var status: String
}
