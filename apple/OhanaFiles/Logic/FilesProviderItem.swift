import FileProvider
import Foundation
import UniformTypeIdentifiers

/// The system's ids for the family's items: the server's, but for the root folder and the trash.
nonisolated struct FilesIdentity: Equatable, Sendable {
    /// The real id of the root folder, which its children name as their parent.
    var rootID: String

    func identifier(of item: FilesItem) -> NSFileProviderItemIdentifier {
        item.id == rootID || (item.isRoot && !item.trashed) ? .rootContainer : NSFileProviderItemIdentifier(item.id)
    }

    /// Where the item shows: at the top of the trash when it was put there itself.
    /// `parentTrashed`: for a server that doesn't say with what it was trashed.
    func parent(of item: FilesItem, parentTrashed: Bool) -> NSFileProviderItemIdentifier {
        if item.trashed, item.trashedWith.map({ $0 == item.id }) ?? !parentTrashed { return .trashContainer }
        guard let parent = item.parentId, parent != rootID, parent != FilesAPI.root else { return .rootContainer }
        return NSFileProviderItemIdentifier(parent)
    }

    static func serverID(_ identifier: NSFileProviderItemIdentifier) -> String {
        identifier == .rootContainer ? FilesAPI.root : identifier.rawValue
    }
}

/// An item as Finder and Files see it. Immutable (unchecked for the framework's version class, which
/// is too).
nonisolated final class FilesProviderItem: NSObject, NSFileProviderItem, @unchecked Sendable {
    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier: NSFileProviderItemIdentifier
    let filename: String
    let contentType: UTType
    let capabilities: NSFileProviderItemCapabilities
    let fileSystemFlags: NSFileProviderFileSystemFlags
    let documentSize: NSNumber?
    let creationDate: Date?
    let contentModificationDate: Date?
    let tagData: Data?
    #if os(iOS)
    /// On the Mac the parent says it.
    var isTrashed: Bool { parentItemIdentifier == .trashContainer && itemIdentifier != .trashContainer }
    #endif
    let itemVersion: NSFileProviderItemVersion

    init(_ item: FilesItem, identity: FilesIdentity, parentTrashed: Bool = false, rootName: String) {
        let identifier = identity.identifier(of: item)
        let isRoot = identifier == .rootContainer
        let parent = isRoot ? .rootContainer : identity.parent(of: item, parentTrashed: parentTrashed)
        itemIdentifier = identifier
        parentItemIdentifier = parent
        // Never empty, the root's neither.
        filename = isRoot || item.name.isEmpty ? (rootName.isEmpty ? "Ohana" : rootName) : item.name
        contentType = item.isFolder ? .folder : FilesTypes.type(ofFile: item.name)
        capabilities = Self.capabilities(item, isRoot: isRoot)
        var flags: NSFileProviderFileSystemFlags = [.userReadable]
        if item.canEdit { flags.insert(.userWritable) }
        // A folder that can't be "executed" can't be opened.
        if item.isFolder { flags.insert(.userExecutable) }
        fileSystemFlags = flags
        documentSize = item.isFolder ? nil : NSNumber(value: item.size)
        let modified = item.mtime > 0 ? item.modified : item.createdAt
        contentModificationDate = modified
        // The server's is when it got the file; the file itself is at least as old as its contents.
        creationDate = [item.createdAt, modified].compactMap(\.self).min()
        tagData = FinderTags.tagData(item.tags)
        itemVersion = NSFileProviderItemVersion(
            contentVersion: Self.contentVersion(item),
            metadataVersion: FilesBase.metadata(item))
    }

    /// The trash itself, which the server has no item for.
    init(trashNamed name: String) {
        itemIdentifier = .trashContainer
        parentItemIdentifier = .trashContainer
        filename = name
        contentType = .folder
        capabilities = [.allowsReading, .allowsContentEnumerating]
        fileSystemFlags = [.userReadable, .userWritable, .userExecutable]
        documentSize = nil
        creationDate = nil
        contentModificationDate = nil
        tagData = nil
        itemVersion = NSFileProviderItemVersion(contentVersion: Data("trash".utf8), metadataVersion: Data("l:".utf8))
    }

    static func capabilities(_ item: FilesItem, isRoot: Bool) -> NSFileProviderItemCapabilities {
        guard item.canEdit else { return [.allowsReading] }
        // For a folder, "writing" is adding to it.
        if isRoot { return [.allowsReading, .allowsWriting] }
        return [.allowsReading, .allowsWriting, .allowsReparenting, .allowsRenaming, .allowsTrashing, .allowsDeleting]
    }

    /// The contents' version: the hash (a folder has no contents).
    static func contentVersion(_ item: FilesItem) -> Data {
        Data((item.isFolder ? FilesBase.folder : item.hash ?? FilesBase.none).utf8.prefix(128))
    }
}

/// What a version the system hands back says: the item as the device last had it in step with the
/// server.
nonisolated struct FilesBase: Equatable, Sendable {
    fileprivate static let folder = "folder"
    fileprivate static let none = "-"
    private static let trashedMark = "t:", liveMark = "l:"

    /// The contents' hash; nil for a folder and for what the server never had.
    var hash: String?
    /// It was in the trash then: deleting that is emptying the device's Trash.
    var trashed = false

    init(hash: String? = nil, trashed: Bool = false) {
        self.hash = hash
        self.trashed = trashed
    }

    init(_ version: NSFileProviderItemVersion) {
        if version.contentVersion != NSFileProviderItemVersion.beforeFirstSyncComponent {
            let text = String(bytes: version.contentVersion, encoding: .utf8) ?? ""
            hash = ["", Self.folder, Self.none].contains(text) ? nil : text
        }
        trashed = version.metadataVersion.starts(with: Data(Self.trashedMark.utf8))
    }

    /// The server's version with whether the item is in the trash (at most 128 bytes).
    static func metadata(_ item: FilesItem) -> Data {
        Data(((item.trashed ? trashedMark : liveMark) + item.version).utf8.prefix(128))
    }
}

/// What the system says of an item it made or changed on disk, as plain values.
nonisolated struct FilesTemplate: Sendable {
    var identifier: NSFileProviderItemIdentifier
    var parent: NSFileProviderItemIdentifier
    var filename: String
    var type: UTType?
    var modified: Date?
    var tags: [String]
    /// The system's tags are in a form this version doesn't know: they stay as they are.
    var hasUnknownTags = false

    init(
        identifier: NSFileProviderItemIdentifier, parent: NSFileProviderItemIdentifier, filename: String,
        type: UTType? = nil, modified: Date? = nil, tags: [String] = []
    ) {
        self.identifier = identifier
        self.parent = parent
        self.filename = filename
        self.type = type
        self.modified = modified
        self.tags = tags
    }

    init(_ item: any NSFileProviderItem) {
        let data: Data? = item.tagData ?? nil
        let names = data.map(FinderTags.names) ?? []
        self.init(
            identifier: item.itemIdentifier, parent: item.parentItemIdentifier, filename: item.filename,
            type: item.contentType, modified: item.contentModificationDate ?? nil,
            tags: FinderTags.cleaned(names ?? []))
        hasUnknownTags = names == nil
    }

    /// The name as the server keeps it.
    var name: String { filename.precomposedStringWithCanonicalMapping }
}
