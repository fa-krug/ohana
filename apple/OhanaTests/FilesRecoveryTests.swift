import FileProvider
import Foundation
import Synchronization
import Testing
@testable import Ohana

// How the extension answers the system, and lets waiting changes go on without the app.

nonisolated struct FilesRecoveryTests {
    private final class Log: Sendable {
        private let codes = Mutex<[NSFileProviderError.Code]>([])
        func add(_ code: NSFileProviderError.Code) { codes.withLock { $0.append(code) } }
        var all: [NSFileProviderError.Code] { codes.withLock { $0 } }
        func count(_ code: NSFileProviderError.Code) -> Int { all.filter { $0 == code }.count }
    }

    private static let timing = FilesRecovery.Timing(
        unreachable: .milliseconds(200), full: .seconds(30), probes: [.milliseconds(20)])

    private func until(_ condition: () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func aSuccessReleasesWhatWaits() {
        let log = Log()
        let recovery = FilesRecovery(timing: Self.timing, probe: { false }, release: { log.add($0) })
        // Also what an earlier process left behind.
        recovery.succeeded()
        #expect(Set(log.all) == [.serverUnreachable, .insufficientQuota])
        recovery.succeeded()
        #expect(log.all.count == 2)
    }

    @Test func anUnreachableServerIsAskedUntilItAnswers() async {
        let log = Log()
        let online = Mutex(false)
        let recovery = FilesRecovery(timing: Self.timing, probe: { online.withLock { $0 } }, release: { log.add($0) })
        recovery.failed(FilesProblem.make(.serverUnreachable))
        try? await Task.sleep(for: .milliseconds(120))
        #expect(log.all.isEmpty)
        online.withLock { $0 = true }
        await until { log.count(.serverUnreachable) == 1 }
        #expect(log.count(.serverUnreachable) == 1)
    }

    @Test func whatFailsAgainIsNotTriedWithoutEnd() async {
        let log = Log()
        let recovery = FilesRecovery(timing: Self.timing, probe: { false }, release: { log.add($0) })
        for _ in 0..<10 {
            recovery.failed(FilesProblem.make(.serverUnreachable))
            recovery.succeeded()
        }
        #expect(log.count(.serverUnreachable) == 1)
        // It isn't forgotten either.
        await until { log.count(.serverUnreachable) == 2 }
        #expect(log.count(.serverUnreachable) == 2)
    }

    @Test func aStoredFileMeansThereIsSpace() {
        let log = Log()
        let recovery = FilesRecovery(timing: Self.timing, probe: { false }, release: { log.add($0) })
        recovery.succeeded()
        recovery.failed(FilesProblem.make(.insufficientQuota))
        // A list that loads says nothing about the disk.
        recovery.succeeded()
        #expect(log.count(.insufficientQuota) == 1)
        recovery.succeeded(stored: true)
        #expect(log.count(.insufficientQuota) == 2)
    }

    @Test func otherErrorsDontWait() {
        let log = Log()
        let recovery = FilesRecovery(timing: Self.timing, probe: { false }, release: { log.add($0) })
        recovery.succeeded()
        recovery.failed(FilesProblem.make(.cannotSynchronize))
        recovery.failed(CocoaError(.fileNoSuchFile) as NSError)
        recovery.succeeded()
        #expect(log.all.count == 2)
    }
}

nonisolated struct FilesCallTests {
    @Test func answersWithTheResult() async {
        let result = await withCheckedContinuation { done in
            _ = FilesCall.run(
                { progress in
                    #expect(progress.totalUnitCount == 100)
                    return 7
                }, done: { done.resume(returning: $0) })
        }
        #expect(result == .success(7))
    }

    @Test func aDownloadThatEndsAfterItsCancellationIsDeleted() async throws {
        let file = try filesTemp("Inhalt")
        let gate = AsyncStream<Void>.makeStream()
        let answers = Mutex<[NSError?]>([])
        let progress = FilesCall.run(
            { _ in
                // Past the point where it could still be stopped.
                for await _ in gate.stream { break }
                return file
            }, discard: { try? FileManager.default.removeItem(at: $0) },
            done: { result in
                answers.withLock { $0.append(result.failure) }
            })
        progress.cancel()
        for _ in 0..<400 where answers.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(answers.withLock { $0.map { $0?.code } } == [NSUserCancelledError])
        gate.continuation.yield()
        gate.continuation.finish()
        for _ in 0..<400 where FileManager.default.fileExists(atPath: file.path) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!FileManager.default.fileExists(atPath: file.path) && answers.withLock { $0.count } == 1)
    }
}

extension Result {
    fileprivate nonisolated var failure: Failure? { if case let .failure(error) = self { error } else { nil } }
}

struct FilesPrivacyTests {
    @Test func bothManifestsSayWhyFileDatesAreRead() throws {
        let plugins = try #require(Bundle.main.builtInPlugInsURL)
        let files = try #require(Bundle(url: plugins.appending(path: "OhanaFiles.appex")))
        for bundle in [Bundle.main, files] {
            let url = try #require(bundle.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
            let manifest =
                try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any]
            let types = try #require(manifest?["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
            let dates = types.first {
                $0["NSPrivacyAccessedAPIType"] as? String == "NSPrivacyAccessedAPICategoryFileTimestamp"
            }
            #expect(dates?["NSPrivacyAccessedAPITypeReasons"] as? [String] == ["C617.1", "3B52.1"])
        }
    }
}
