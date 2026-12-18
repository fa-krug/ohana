import FileProvider
import Foundation

@testable import Ohana

nonisolated func filesTemp(_ text: String) throws -> URL {
    let file = FileManager.default.temporaryDirectory.appending(path: "files-test-\(UUID().uuidString)")
    try Data(text.utf8).write(to: file)
    return file
}

nonisolated func baseVersion(_ text: String?) -> NSFileProviderItemVersion {
    NSFileProviderItemVersion(
        contentVersion: text.map { Data(FakeFiles.sha(Data($0.utf8)).utf8) }
            ?? NSFileProviderItemVersion.beforeFirstSyncComponent,
        metadataVersion: Data("l:1".utf8))
}

nonisolated func itemID(_ raw: String) -> NSFileProviderItemIdentifier { NSFileProviderItemIdentifier(raw) }

/// The domain and code a call fails with.
nonisolated func filesProblem(_ work: () async throws -> Void) async -> NSError? {
    do {
        try await work()
        return nil
    } catch {
        return FilesProblem.from(error)
    }
}

nonisolated func isProviderError(_ error: NSError?, _ code: NSFileProviderError.Code) -> Bool {
    error?.domain == NSFileProviderErrorDomain && error?.code == code.rawValue
}

nonisolated final class FilesCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

extension FilesProvider {
    /// The calls as the system makes them, with its version of the item.
    nonisolated func modify(
        _ template: FilesTemplate, base: NSFileProviderItemVersion, fields: NSFileProviderItemFields,
        contents: URL?, options: NSFileProviderModifyItemOptions = []
    ) async throws -> Outcome {
        try await modify(
            Edit(template: template, base: FilesBase(base), fields: fields, contents: contents, options: options))
    }

    nonisolated func delete(
        _ identifier: NSFileProviderItemIdentifier, base: NSFileProviderItemVersion,
        recursive: Bool
    ) async throws {
        try await delete(identifier, base: FilesBase(base), recursive: recursive)
    }
}
