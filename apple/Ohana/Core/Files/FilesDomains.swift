import FileProvider
import Foundation
import Observation
import os
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

// The app's side of the family's files in Finder and Files (phase 14): one File Provider domain per
// family of the signed-in account, while the server keeps files and has the knowledge base on. The
// extension (OhanaFiles) does the work; the app adds the places, leaves it the families in the
// Keychain (`FilesDomainMap`) and tells it when to look for changes. Not in the demo.
//
// A place goes only when the user signs out, or someone else signs in. A token the server doesn't
// know any more, the module turned off or a server that doesn't answer only make it wait: on iOS
// a removed place takes with it what wasn't uploaded.

/// What the user has to decide before changes are lost.
struct FilesQuestion: Equatable, Identifiable {
    enum Kind: Equatable {
        /// Signing out removes the places.
        case signOut
        /// Places of another account or of a family the account left.
        case leftovers
    }

    let id = UUID()
    var kind: Kind
    var places: [FilesDomainRecord]

    /// "Krug and Maier".
    var names: String { places.map(\.name).formatted(.list(type: .and)) }
}

@Observable
final class FilesDomains {
    static let shared = FilesDomains(isOff: isTest)

    /// The families' places in Finder and Files on this device.
    private(set) var records: [FilesDomainRecord] = []
    /// Places the user turned off (System Settings, the Files app), by domain id.
    private(set) var turnedOff: Set<String> = []
    /// Folders with changes that weren't uploaded when their place was removed (the Mac), until the
    /// user has seen it; remembered across launches.
    private(set) var preserved: [FilesPreserved] {
        didSet { defaults.set(try? JSONEncoder().encode(preserved), forKey: Self.preservedKey) }
    }
    /// Shown by `FilesNotices`; answered with `answer`.
    private(set) var question: FilesQuestion?

    @ObservationIgnored private let platform: any FilesPlatform
    @ObservationIgnored private let places: FilesPlaces
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let push: FilesPush?
    @ObservationIgnored private let isOff: Bool
    @ObservationIgnored private var queue: Task<Void, Never>?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var soon: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var signOutAnswer: CheckedContinuation<Bool, Never>?
    /// Places asked about since the app started: once is enough.
    @ObservationIgnored private var asked: Set<String> = []

    private static let preservedKey = "filesPreserved"

    /// Never in the tests: their host is this app, with the real one's domains.
    nonisolated private static let isTest: Bool = {
        let environment = ProcessInfo.processInfo.environment
        let keys = ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestSessionIdentifier"]
        return keys.contains { environment[$0] != nil } || NSClassFromString("XCTestCase") != nil
    }()

    private convenience init(isOff: Bool) {
        self.init(platform: FilesSystem(), defaults: .standard, push: .shared, isOff: isOff)
    }

    init(
        platform: any FilesPlatform, defaults: UserDefaults, push: FilesPush? = nil, patience: Double = 8,
        isOff: Bool = false
    ) {
        self.platform = platform
        self.defaults = defaults
        self.push = push
        self.isOff = isOff
        places = FilesPlaces(platform: platform, patience: patience)
        preserved =
            defaults.data(forKey: Self.preservedKey)
            .flatMap { try? JSONDecoder().decode([FilesPreserved].self, from: $0) } ?? []
    }

    /// Whether a server keeps the family's files, so that Finder and Files can show them.
    static func isAvailable(_ info: ServerInfo?) -> Bool {
        info?.files == true && info?.hasKnowledge == true
    }

    /// Looks for changes every 15 minutes while the app runs (a push tells sooner, `FilesPush`).
    func start() {
        guard timer == nil, !isOff else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 15 * 60, repeats: true) { _ in
            MainActor.assumeIsolated { FilesDomains.shared.signal() }
        }
        // What signing out began and didn't finish.
        enqueue { [weak self, places] in self?.preserved += await places.resume().preserved }
        // Known at once, offline too; `update` brings them in line.
        look()
        // The user turned a place on or off.
        NotificationCenter.default.addObserver(forName: .fileProviderDomainDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { FilesDomains.shared.look() }
        }
    }

    /// The places as they are, changing nothing.
    private func look() {
        enqueue { [weak self, places] in
            guard let found = await places.current() else { return }
            self?.records = found.records
            self?.turnedOff = found.turnedOff
        }
    }

    // MARK: Matching the account

    /// Brings the places in line with the account, once the server answered for it. With the files or
    /// the module off they wait as they are.
    func update(client: APIClient, account: String, families: [FamilySummary], info: ServerInfo?) {
        guard !isOff, !client.isDemo, Self.isAvailable(info) else { return }
        let owner = FilesOwner(server: client.baseURL, account: account, device: AppModel.deviceName)
        let wanted = families.map { FilesFamily(id: $0.id, name: $0.name, canEdit: $0.canEdit) }
        enqueue { [weak self] in
            guard let self, await apply(owner, families: wanted) else { return }
            push?.update(client: client, info: info, domains: records)
        }
    }

    /// Whether anything could be done.
    func apply(_ owner: FilesOwner, families: [FilesFamily]) async -> Bool {
        guard let result = await places.apply(owner, families: families) else { return false }
        records = result.records
        turnedOff = result.turnedOff
        preserved += result.preserved
        let new = result.unsynced.filter { !asked.contains($0.id) }
        if !new.isEmpty, question == nil {
            asked.formUnion(new.map(\.id))
            question = FilesQuestion(kind: .leftovers, places: new)
        }
        return true
    }

    /// The server doesn't know the device's token any more: the places stay and wait for someone to
    /// sign in.
    func disconnected() {
        push?.stop()
        records = []
    }

    /// Before a new token is stored (`AppModel.didPair`): it may be another account's, so the places
    /// send nothing until `update` knows.
    func suspend() async {
        guard !isOff else { return }
        await finish { [places] in places.suspend() }
    }

    // MARK: Signing out

    /// Removes the places, after their changes had some seconds to reach the server. Where that would
    /// delete some (iOS), the user is asked first; false: they'd rather stay signed in.
    func signOut() async -> Bool {
        guard !isOff else { return true }
        var unsynced: [FilesDomainRecord] = []
        await finish { [places] in unsynced = await places.unsynced() }
        if !unsynced.isEmpty, await !ask(unsynced) { return false }
        push?.stop()
        await finish { [weak self, places] in
            let result = await places.remove()
            self?.preserved += result.preserved
            self?.records = []
        }
        return true
    }

    /// The account is gone from the server: the places go too. Nothing can be uploaded any more, so nobody
    /// is asked; the Mac keeps what wasn't in a folder (`preserved`).
    func accountDeleted() async {
        guard !isOff else { return }
        push?.stop()
        await finish { [weak self, places] in
            let result = await places.remove()
            self?.preserved += result.preserved
            self?.records = []
        }
    }

    private func ask(_ unsynced: [FilesDomainRecord]) async -> Bool {
        await withCheckedContinuation { continuation in
            signOutAnswer?.resume(returning: false)
            signOutAnswer = continuation
            question = FilesQuestion(kind: .signOut, places: unsynced)
        }
    }

    /// The user's answer to `question`: whether the changes may go.
    func answer(_ remove: Bool) {
        guard let asked = question else { return }
        question = nil
        switch asked.kind {
        case .signOut:
            signOutAnswer?.resume(returning: remove)
            signOutAnswer = nil
        case .leftovers:
            guard remove else { return }
            let ids = Set(asked.places.map(\.id))
            enqueue { [weak self, places] in self?.preserved += await places.remove(ids).preserved }
        }
    }

    func dismissPreserved(_ item: FilesPreserved) {
        preserved.removeAll { $0.id == item.id }
    }

    /// One thing after the other: a sign-out waits for a sync under way.
    private func enqueue(_ work: @escaping () async -> Void) {
        let previous = queue
        queue = Task {
            await previous?.value
            await work()
        }
    }

    private func finish(_ work: @escaping () async -> Void) async {
        enqueue(work)
        await queue?.value
    }

    // MARK: Telling the extension

    /// The app is in front again: what waits for the server is tried again, and the extension looks
    /// for changes.
    func becameActive() {
        for record in records { platform.resolve(FilesPlaces.waitingCodes, id: record.id) }
        signal()
        push?.registerIfNeeded()
    }

    /// The system asks the extension what changed (of one family, or of all).
    func signal(familyID: String? = nil) {
        for record in records where familyID == nil || record.familyID == familyID { platform.signal(id: record.id) }
    }

    /// The same in a moment, once for a burst of the app's own changes.
    func signalSoon(familyID: String) {
        guard record(familyID: familyID) != nil else { return }
        soon[familyID]?.cancel()
        soon[familyID] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { self?.signal(familyID: familyID) }
        }
    }

    // MARK: Places

    func record(familyID: String) -> FilesDomainRecord? { records.first { $0.familyID == familyID } }

    /// Whether the family's files show in Finder / Files here: their place is there and turned on.
    func shows(familyID: String) -> Bool {
        record(familyID: familyID).map { !turnedOff.contains($0.id) } ?? false
    }

    /// Where a file or folder of the family shows on this device (nil: the family's own folder). Take
    /// its security scope and coordinate to read it.
    func userVisibleURL(familyID: String, itemID: String? = nil) async throws -> URL {
        guard let record = record(familyID: familyID) else { throw FilesPlaceError.notShown }
        return try await FilesSystem.userVisibleURL(itemID, in: record.id)
    }

    /// *Show in Finder* / *Show in Files*.
    func show(familyID: String, itemID: String? = nil) async throws {
        let url = try await userVisibleURL(familyID: familyID, itemID: itemID)
        #if os(macOS)
        NSWorkspace.shared.activateFileViewerSelecting([url])
        #else
        // The Files app's own scheme, with the file's path.
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.scheme = "shareddocuments"
        guard let link = components?.url, await UIApplication.shared.open(link) else { throw FilesPlaceError.notShown }
        #endif
    }

    /// Whether a file or folder the user picked is one of Ohana's own places or in one (an inbox
    /// can't be).
    nonisolated static func isInOhana(_ url: URL) async -> Bool {
        await FilesSystem.isOwn(url)
    }
}

nonisolated enum FilesPlaceError: LocalizedError {
    case notShown

    var errorDescription: String? {
        #if os(macOS)
        String(localized: "This file isn’t in Finder on this Mac yet.")
        #else
        String(localized: "This file isn’t in the Files app on this device yet.")
        #endif
    }
}
