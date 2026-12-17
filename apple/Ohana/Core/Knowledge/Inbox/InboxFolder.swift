import Foundation

/// Why a folder can't be an inbox.
nonisolated enum InboxFolderError: LocalizedError, Equatable, Sendable {
    case unreadable
    /// It is, holds or lies in a knowledge folder linked on this device.
    case knowledgeFolder
    /// It is, holds or lies in Ohana's own place in Finder and Files.
    case ohana
    /// It is, holds or lies in another family's inbox.
    case otherInbox
    /// The home folder, a whole disk, all of iCloud Drive: everything in it would go.
    case tooMuch

    var errorDescription: String? {
        switch self {
        case .unreadable:
            String(localized: "Ohana can’t open this folder.")
        case .knowledgeFolder:
            String(localized: "The inbox can’t be the knowledge folder, in it or around it. Choose another folder.")
        case .ohana:
            String(localized: "The inbox can’t be Ohana’s own place, in it or around it. Choose another folder.")
        case .otherInbox:
            String(localized: "Another family’s inbox is here already. Choose another folder.")
        case .tooMuch:
            String(localized: "That’s too much: everything in the inbox is imported. Choose a folder of its own.")
        }
    }
}

/// Where an inbox may be: pure, from the paths.
nonisolated struct InboxPlacement: Sendable {
    /// The knowledge folders linked on this device.
    var knowledge: [URL] = []
    /// Ohana's places in Finder and Files.
    var ohana: [URL] = []
    /// The other families' inboxes.
    var inboxes: [URL] = []
    /// Folders nobody means to empty: an inbox can't be or hold one.
    var broad: [URL] = InboxPlacement.broadFolders

    func check(_ folder: URL) throws(InboxFolderError) {
        if broad.contains(where: { Self.isInside($0, folder) }) { throw .tooMuch }
        if knowledge.contains(where: { Self.touches($0, folder) }) { throw .knowledgeFolder }
        if ohana.contains(where: { Self.touches($0, folder) }) { throw .ohana }
        if inboxes.contains(where: { Self.touches($0, folder) }) { throw .otherInbox }
    }

    /// One is the other, or in it.
    static func touches(_ one: URL, _ other: URL) -> Bool {
        isInside(one, other) || isInside(other, one)
    }

    /// `inner` is `outer` or somewhere in it (links resolved, as disks compare names: case and Unicode
    /// form ignored).
    static func isInside(_ inner: URL, _ outer: URL) -> Bool {
        let inner = parts(inner), outer = parts(outer)
        return inner.count >= outer.count && Array(inner.prefix(outer.count)) == outer
    }

    private static func parts(_ url: URL) -> [String] {
        url.resolvingSymlinksInPath().standardizedFileURL.pathComponents.map {
            $0.precomposedStringWithCanonicalMapping.lowercased()
        }
    }

    /// The home folder (and so what is above it), all of iCloud Drive, the library.
    private static var broadFolders: [URL] {
        var home = URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory)
        #if os(macOS)
        // The sandbox says its container is the home folder.
        if let entry = getpwuid(getuid()), let path = entry.pointee.pw_dir {
            home = URL(filePath: String(cString: path), directoryHint: .isDirectory)
        }
        #endif
        let library = home.appending(path: "Library", directoryHint: .isDirectory)
        return [home, library.appending(path: "Mobile Documents/com~apple~CloudDocs", directoryHint: .isDirectory)]
    }
}

/// The inbox of one family on this device: a folder the user chose, kept as a security-scoped bookmark
/// per server and family (as `KnowledgeFolder`). Signing out forgets it and leaves its files.
nonisolated struct InboxFolder: @unchecked Sendable {
    let location: KnowledgeLocation
    var defaults: UserDefaults = .standard

    static let defaultsPrefix = "knowledgeInbox."

    enum State: Equatable, Sendable {
        case none
        /// Chosen, but it can't be found any more.
        case missing
        case chosen(URL)

        var url: URL? {
            if case let .chosen(url) = self { url } else { nil }
        }
    }

    private var key: String { "\(Self.defaultsPrefix)\(location.serverKey).\(location.familyID)" }

    var isChosen: Bool { defaults.data(forKey: key) != nil }

    /// The folder (a stale bookmark is renewed).
    func state() -> State {
        guard let bookmark = defaults.data(forKey: key) else { return .none }
        guard let resolved = FolderBookmark.resolve(bookmark) else { return .missing }
        if let renewed = resolved.renewed { defaults.set(renewed, forKey: key) }
        return .chosen(resolved.url)
    }

    /// `state`, off the main actor: finding the folder may take a while.
    @concurrent
    func current() async -> State { state() }

    /// Makes `url` (from the folder picker) the inbox, where it may be one.
    func choose(_ url: URL) async throws {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard ScanFiler.isFolder(url) else { throw InboxFolderError.unreadable }
        try await check(url)
        defaults.set(try FolderBookmark.make(url), forKey: key)
    }

    /// Whether `url` may be the inbox with what is linked on this device now (asked before each import
    /// as well: a place of Ohana's may have come since).
    func check(_ url: URL) async throws {
        var placement = InboxPlacement()
        placement.knowledge = folders(KnowledgeLocation.defaultsPrefix, bookmark: KnowledgeFolder.bookmark(in:))
        placement.inboxes = folders(Self.defaultsPrefix) { $0 }
        placement.ohana = await FilesDomains.shared.places()
        try placement.check(url)
        if await FilesDomains.isInOhana(url) { throw InboxFolderError.ohana }
    }

    func forget() {
        defaults.removeObject(forKey: key)
    }

    /// The folders kept on this device under `prefix`, this family's own inbox left out.
    private func folders(_ prefix: String, bookmark: (Data) -> Data?) -> [URL] {
        defaults.dictionaryRepresentation().compactMap { name, value in
            guard name.hasPrefix(prefix), name != key, let data = value as? Data, let mark = bookmark(data) else {
                return nil
            }
            return FolderBookmark.resolve(mark)?.url
        }
    }

    /// Signed out: every inbox of `server` is forgotten.
    static func removeAll(server: URL, defaults: UserDefaults = .standard) {
        let key = KnowledgeLocation.serverKey(KnowledgeMarker.serverID(server))
        for name in defaults.dictionaryRepresentation().keys where name.hasPrefix("\(defaultsPrefix)\(key).") {
            defaults.removeObject(forKey: name)
        }
    }
}

private extension FilesDomains {
    /// The families' own folders in Finder and Files on this device.
    func places() async -> [URL] {
        var urls: [URL] = []
        for record in records {
            if let url = try? await userVisibleURL(familyID: record.familyID) { urls.append(url) }
        }
        return urls
    }
}
