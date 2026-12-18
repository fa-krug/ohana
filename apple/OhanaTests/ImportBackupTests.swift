import Foundation
import Testing
@testable import Ohana

/// When the Trash may be emptied: after the files and the database were both backed up.
@MainActor
struct ImportBackupTests {
    private static let noon = Date(timeIntervalSince1970: 1_800_000_000)

    private func backup(files: Double?, database: Double?, pending: Int? = 0,
                        configured: Bool = true) -> KnowledgeStatusInfo.Backup {
        func text(_ seconds: Double?) -> String? {
            seconds.map { Self.noon.addingTimeInterval($0).formatted(.iso8601) }
        }
        return .init(configured: configured, lastAt: text(files), databaseAt: text(database), pending: pending)
    }

    private func directory() -> URL {
        let name = "backup-\(UUID().uuidString)"
        return FileManager.default.temporaryDirectory.appending(path: name, directoryHint: .isDirectory)
    }

    @Test func bothHaveToBeNewerAndNothingMayWait() {
        func safe(_ backup: KnowledgeStatusInfo.Backup) -> Bool { ImportBackup.isSafe(Self.noon, backup) }
        #expect(safe(backup(files: 60, database: 60)))
        #expect(!safe(backup(files: 60, database: -60)))
        #expect(!safe(backup(files: -60, database: 60)))
        #expect(!safe(backup(files: 0, database: 0)))
        #expect(!safe(backup(files: 60, database: 60, pending: 1)))
        #expect(!safe(backup(files: nil, database: 60)) && !safe(backup(files: 60, database: nil)))
        #expect(!safe(backup(files: 60, database: 60, configured: false)))
    }

    @Test func waitsOverARelaunchThenSaysSoOnce() async {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = ImportBackup(directory: folder) { nil }
        await first.check(backup(files: 60, database: 60))
        #expect(first.state == .none)
        await first.trashed(now: Self.noon)

        let again = ImportBackup(directory: folder) { nil }
        await again.check(backup(files: 60, database: -60))
        #expect(again.state == .waiting)
        // An answer without the backup's state, or none set up: nothing is promised, nothing forgotten.
        await again.check(nil)
        #expect(again.state == .none)
        await again.check(backup(files: 60, database: 60, configured: false))
        #expect(again.state == .none && again.trashedAt == Self.noon)
        await again.check(backup(files: 60, database: 60))
        #expect(again.state == .done)
        again.seen()
        await again.check(backup(files: 60, database: 60))
        #expect(again.state == .none)
        let last = ImportBackup(directory: folder) { nil }
        await last.check(backup(files: -60, database: -60))
        #expect(last.state == .none)
    }

    @Test func somethingNewStartsItOver() async {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let watch = ImportBackup(directory: folder) { nil }
        await watch.trashed(now: Self.noon)
        await watch.check(backup(files: 60, database: 60))
        #expect(watch.state == .done)
        await watch.trashed(now: Self.noon.addingTimeInterval(120))
        await watch.check(backup(files: 60, database: 60))
        #expect(watch.state == .waiting)
    }

    @Test func aDeviceWhoseClockIsBehindDoesntPromiseTooEarly() async {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let watch = ImportBackup(directory: folder) { Self.noon.addingTimeInterval(600) }
        await watch.trashed(now: Self.noon)
        await watch.check(backup(files: 300, database: 300))
        #expect(watch.state == .waiting)
        await watch.check(backup(files: 660, database: 660))
        #expect(watch.state == .done)
    }

    @Test func theInboxAndTheMoveNoteIt() async throws {
        let device = try ImportDevice()
        defer { device.clean() }
        let parts = try device.parts()
        try await parts.inbox.choose(device.root)
        device.server.answer("PUT /knowledge/files/upload", 400)
        try device.write("x", "a.txt")
        _ = await parts.inbox.run()
        // It stayed: nothing to keep the Trash for.
        #expect(parts.backup.trashedAt == nil)
        _ = await parts.inbox.run(asked: true)
        #expect(parts.backup.trashedAt != nil)

        let other = try ImportDevice()
        defer { other.clean() }
        let moving = try other.parts(try other.indexer(linked: true))
        try other.write("x", "a.txt")
        try await moving.move.start()
        _ = await moving.move.run()
        #expect(moving.move.finished && moving.backup.trashedAt != nil)
    }
}
