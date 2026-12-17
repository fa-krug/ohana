import FileProvider
import Foundation
import os

/// The File Provider framework and the Keychain, as far as the app needs them for the family's files
/// (`FilesSystem`; the tests have one of their own).
nonisolated protocol FilesPlatform: Sendable {
    /// Removing a place keeps what wasn't uploaded in a folder (the Mac); else it is gone with it.
    var keepsUnsynced: Bool { get }
    /// The server the app is connected to, as its extensions see it.
    func connectedServer() -> URL?
    func readRecords() -> FilesDomainMap.Reading
    /// Whether they are stored.
    func saveRecords(_ records: [FilesDomainRecord]) -> Bool

    func domains() async throws -> [FilesDomainInfo]
    /// One that exists gets the name.
    func add(id: String, name: String) async throws
    /// The folder with what wasn't uploaded, where the system keeps it and there was something.
    func remove(id: String, name: String) async throws -> URL?
    /// Returns once every change made in the place was taken by the server; throws when one can't be,
    /// the system can't say, or the time is up.
    func waitForUploads(id: String, within seconds: Double) async throws
    func signal(id: String)
    func resolve(_ codes: [NSFileProviderError.Code], id: String)
}

/// A domain the system has.
nonisolated struct FilesDomainInfo: Equatable, Sendable {
    var id: String
    var name: String
    /// The user lets it show (System Settings, the Files app).
    var enabled = true
}

nonisolated struct FilesSystem: FilesPlatform {
    private static let log = Logger(subsystem: "de.fa-krug.Ohana", category: "files")

    #if os(macOS)
    let keepsUnsynced = true
    #else
    let keepsUnsynced = false
    #endif

    func connectedServer() -> URL? { SharedConnection.load()?.server }
    func readRecords() -> FilesDomainMap.Reading { FilesDomainMap.read() }
    func saveRecords(_ records: [FilesDomainRecord]) -> Bool { FilesDomainMap.save(records) }

    private func domain(_ id: String, name: String = "") -> NSFileProviderDomain {
        let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(id), displayName: name)
        domain.supportsSyncingTrash = true
        #if os(macOS)
        domain.supportsStringSearchRequest = true
        #endif
        return domain
    }

    private func manager(_ id: String) -> NSFileProviderManager? { NSFileProviderManager(for: domain(id)) }

    @concurrent
    func domains() async throws -> [FilesDomainInfo] {
        try await NSFileProviderManager.domains().map {
            FilesDomainInfo(id: $0.identifier.rawValue, name: $0.displayName, enabled: $0.userEnabled)
        }
    }

    @concurrent
    func add(id: String, name: String) async throws {
        try await NSFileProviderManager.add(domain(id, name: name))
    }

    @concurrent
    func remove(id: String, name: String) async throws -> URL? {
        #if os(macOS)
        let url = try await NSFileProviderManager.remove(domain(id, name: name), mode: .preserveDirtyUserData)
        // Nothing was waiting: nothing to tell. A folder that can't be read is told anyway.
        guard let url, (try? FileManager.default.contentsOfDirectory(atPath: url.path))?.isEmpty != true else {
            return nil
        }
        return url
        #else
        _ = try await NSFileProviderManager.remove(domain(id, name: name), mode: .removeAll)
        return nil
        #endif
    }

    @concurrent
    func waitForUploads(id: String, within seconds: Double) async throws {
        guard let manager = manager(id) else { throw FilesProblem.make(.cannotSynchronize) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let lock = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable ((any Error)?) -> Void = { error in
                let first = lock.withLock { done in
                    defer { done = true }
                    return !done
                }
                guard first else { return }
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
            manager.waitForChanges(below: .rootContainer) { finish($0) }
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { finish(CocoaError(.userCancelled)) }
        }
    }

    func signal(id: String) {
        manager(id)?.signalEnumerator(for: .workingSet) { error in
            guard let error else { return }
            Self.log.error("Can't signal changes: \(error.localizedDescription, privacy: .public)")
        }
    }

    func resolve(_ codes: [NSFileProviderError.Code], id: String) {
        guard let manager = manager(id) else { return }
        for code in codes { manager.signalErrorResolved(NSFileProviderError(code)) { _ in } }
    }

    // MARK: Files on this device

    @concurrent
    static func userVisibleURL(_ item: String?, in id: String) async throws -> URL {
        guard let manager = FilesSystem().manager(id) else { throw FilesPlaceError.notShown }
        return try await manager.getUserVisibleURL(for: item.map { NSFileProviderItemIdentifier($0) } ?? .rootContainer)
    }

    @concurrent
    static func isOwn(_ url: URL) async -> Bool {
        (try? await NSFileProviderManager.identifierForUserVisibleFile(at: url)) != nil
    }
}
