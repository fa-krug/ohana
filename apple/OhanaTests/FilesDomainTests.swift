import FileProvider
import Foundation
import Testing
@testable import Ohana

// Which places the app adds to Finder and Files, and above all when it takes one away: on iOS what
// wasn't uploaded goes with it. Against a system in memory.

/// The File Provider framework and the Keychain, as the tests want them.
nonisolated final class FakePlatform: FilesPlatform, @unchecked Sendable {
    struct Failure: Error {}

    private let lock = NSLock()
    private var reading = FilesDomainMap.Reading.missing
    private var names: [String: String] = [:]
    private var log: [String] = []
    private var dirtyIDs: Set<String> = []
    private var offIDs: Set<String> = []
    private var refusal = false
    private var full = false

    let keepsUnsynced: Bool
    let server: URL?

    init(keepsUnsynced: Bool = false, server: URL? = URL(string: "https://ohana.example")) {
        self.keepsUnsynced = keepsUnsynced
        self.server = server
    }

    /// Domain id → name.
    var existing: [String: String] {
        get { lock.withLock { names } }
        set { lock.withLock { names = newValue } }
    }
    var stored: FilesDomainMap.Reading {
        get { lock.withLock { reading } }
        set { lock.withLock { reading = newValue } }
    }
    var records: [FilesDomainRecord] { if case let .records(records) = stored { records } else { [] } }
    /// Places with changes that weren't uploaded.
    var dirty: Set<String> {
        get { lock.withLock { dirtyIDs } }
        set { lock.withLock { dirtyIDs = newValue } }
    }
    /// Places the user turned off.
    var turnedOff: Set<String> {
        get { lock.withLock { offIDs } }
        set { lock.withLock { offIDs = newValue } }
    }
    var refusesRemoval: Bool {
        get { lock.withLock { refusal } }
        set { lock.withLock { refusal = newValue } }
    }
    var refusesSaving: Bool {
        get { lock.withLock { full } }
        set { lock.withLock { full = newValue } }
    }
    var calls: [String] { lock.withLock { log } }

    func connectedServer() -> URL? { server }
    func readRecords() -> FilesDomainMap.Reading { stored }
    func saveRecords(_ records: [FilesDomainRecord]) -> Bool {
        guard !refusesSaving else { return false }
        stored = records.isEmpty ? .missing : .records(records)
        return true
    }

    func domains() async throws -> [FilesDomainInfo] {
        let off = turnedOff
        return existing.sorted { $0.key < $1.key }
            .map { FilesDomainInfo(id: $0.key, name: $0.value, enabled: !off.contains($0.key)) }
    }
    func add(id: String, name: String) async throws {
        lock.withLock {
            names[id] = name; log.append("add \(name)")
        }
    }
    func remove(id: String, name: String) async throws -> URL? {
        if refusesRemoval { throw Failure() }
        return lock.withLock {
            names[id] = nil
            log.append("remove \(name)")
            return keepsUnsynced && dirtyIDs.contains(id) ? URL(filePath: "/kept/\(name)") : nil
        }
    }
    func waitForUploads(id: String, within seconds: Double) async throws { if dirty.contains(id) { throw Failure() } }
    func signal(id: String) { lock.withLock { log.append("signal \(id)") } }
    func resolve(_ codes: [NSFileProviderError.Code], id: String) {
        lock.withLock { log.append("resolve \(codes.map { String($0.rawValue) }.joined(separator: " ")) \(id)") }
    }
}

nonisolated private let home = URL(string: "https://ohana.example")!

nonisolated private func record(
    _ id: String, _ family: String, _ name: String, account: String = "u1", server: URL = home,
    canEdit: Bool = true
) -> FilesDomainRecord {
    FilesDomainRecord(
        id: id, server: server, account: account, familyID: family, name: name, canEdit: canEdit, device: "Mac")
}

nonisolated private let owner = FilesOwner(server: home, account: "u1", device: "Mac")
nonisolated private let krug = FilesFamily(id: "f1", name: "Krug", canEdit: true)

nonisolated struct FilesDomainPlanTests {
    private func plan(
        _ records: [FilesDomainRecord], _ existing: [String: String], _ families: [FilesFamily]
    ) -> FilesDomainPlan {
        FilesDomainPlan.make(records: records, existing: existing, owner: owner, families: families, newID: { "new" })
    }

    @Test func addsANewFamily() {
        let plan = plan([], [:], [krug])
        #expect(plan.records == [record("new", "f1", "Krug")] && plan.add == plan.records)
    }

    @Test func nothingToDo() {
        let records = [record("d1", "f1", "Krug")]
        #expect(plan(records, ["d1": "Krug"], [krug]) == FilesDomainPlan(records: records))
    }

    @Test func renamesAndNotesTheRole() {
        let plan = plan(
            [record("d1", "f1", "Krug", canEdit: false)], ["d1": "Krug"],
            [FilesFamily(id: "f1", name: "Krug/Maier", canEdit: true)])
        #expect(plan.add.map(\.name) == ["Krug-Maier"] && plan.add.map(\.id) == ["d1"] && plan.roleChanged == ["d1"])
    }

    @Test func addsAgainWhatTheSystemLost() {
        #expect(plan([record("d1", "f1", "Krug")], [:], [krug]).add.map(\.id) == ["d1"])
    }

    @Test func namesAreUnique() {
        var number = 0
        let families = [
            krug, FilesFamily(id: "f2", name: "krug", canEdit: true), FilesFamily(id: "f3", name: " ", canEdit: true)
        ]
        // "Krug" is also a place that stays although it isn't the account's.
        let plan = FilesDomainPlan.make(
            records: [], existing: ["old": "Krug"], owner: owner, families: families,
            newID: {
                number += 1
                return "d\(number)"
            })
        #expect(plan.records.map(\.name) == ["Krug 2", "krug 3", "Ohana"])
    }

    @Test func recordsRoundTripAndIdsSuitTheRelay() throws {
        let records = [record("d1", "f1", "Krug & Söhne")]
        let text = try #require(FilesDomainMap.encode(records))
        #expect(FilesDomainMap.reading(.value(text)) == .records(records))
        #expect(FilesDomainMap.reading(.missing) == .missing)
        // Not empty: nothing may be removed because of it.
        #expect(
            FilesDomainMap.reading(.value("junk")) == .unreadable && FilesDomainMap.reading(.unreadable) == .unreadable)
        #expect(FilesDomainRecord.newID().wholeMatch(of: /[A-Za-z0-9_-]{1,64}/) != nil)
    }

    @MainActor @Test func onlyWithAServerThatKeepsFiles() throws {
        let json =
            #"{"name": "Ohana", "version": "1", "apiVersion": 1, "modules": ["calendar", "knowledge"], "files": true}"#
        var info = try JSONDecoder().decode(ServerInfo.self, from: Data(json.utf8))
        #expect(FilesDomains.isAvailable(info))
        info.modules = ["calendar"]
        #expect(!FilesDomains.isAvailable(info) && !FilesDomains.isAvailable(.legacy) && !FilesDomains.isAvailable(nil))
    }
}

@MainActor
struct FilesDomainsTests {
    private let defaults: UserDefaults
    private let suite = "files-tests-\(UUID().uuidString)"

    init() { defaults = UserDefaults(suiteName: suite)! }

    /// Signed in with one family and its place.
    private func signedIn(_ platform: FakePlatform) async -> FilesDomains {
        platform.stored = .records([record("d1", "f1", "Krug")])
        platform.existing = ["d1": "Krug"]
        let domains = FilesDomains(platform: platform, defaults: defaults, patience: 0)
        #expect(await domains.apply(owner, families: [krug]))
        return domains
    }

    private func until(_ condition: () -> Bool) async {
        for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func aPlaceTurnedOffDoesntShow() async {
        let platform = FakePlatform()
        let domains = await signedIn(platform)
        #expect(domains.shows(familyID: "f1") && !domains.shows(familyID: "f2"))
        platform.turnedOff = ["d1"]
        #expect(await domains.apply(owner, families: [krug]))
        #expect(!domains.shows(familyID: "f1") && domains.record(familyID: "f1") != nil)
    }

    // MARK: What doesn't remove a place

    @Test func aRevokedTokenOnlyMakesItWait() async {
        let platform = FakePlatform()
        platform.dirty = ["d1"]
        let domains = await signedIn(platform)
        domains.disconnected()
        await domains.suspend()
        #expect(platform.existing == ["d1": "Krug"] && platform.records.map(\.state) == [.suspended])
        // The same account again: it goes on, with its changes.
        #expect(await domains.apply(owner, families: [krug]))
        #expect(platform.records == [record("d1", "f1", "Krug")] && domains.records == platform.records)
        #expect(!platform.calls.contains { $0.hasPrefix("remove") || $0.hasPrefix("add") })
        #expect(platform.calls.contains("resolve -1004 -1003 -1000 d1") && domains.question == nil)
    }

    @Test func theModuleTurnedOffKeepsIt() async {
        let platform = FakePlatform()
        let domains = await signedIn(platform)
        let client = APIClient(baseURL: home, token: "t")
        domains.update(
            client: client, account: "u1", families: [],
            info: ServerInfo(name: "", version: "", apiVersion: 1, modules: []))
        await domains.suspend()
        #expect(platform.existing == ["d1": "Krug"])
    }

    @Test(arguments: [FilesDomainMap.Reading.unreadable, .missing])
    func recordsThatCantBeReadRemoveNothing(_ reading: FilesDomainMap.Reading) async {
        let platform = FakePlatform()
        platform.existing = ["d1": "Krug", "d2": "Maier"]
        platform.stored = reading
        let domains = FilesDomains(platform: platform, defaults: defaults, patience: 0)
        _ = await domains.apply(owner, families: [krug])
        #expect(Set(platform.existing.keys).isSuperset(of: ["d1", "d2"]))
        #expect(await domains.signOut())
        #expect(Set(platform.existing.keys).isSuperset(of: ["d1", "d2"]))
    }

    @Test func withoutStoredRecordsNothingIsAdded() async {
        let platform = FakePlatform()
        platform.refusesSaving = true
        let domains = FilesDomains(platform: platform, defaults: defaults, patience: 0)
        #expect(await !domains.apply(owner, families: [krug]))
        #expect(platform.existing.isEmpty && domains.records.isEmpty)
    }

    // MARK: Signing out

    @Test func signingOutAsksBeforeChangesAreLost() async {
        let platform = FakePlatform()
        let domains = await signedIn(platform)
        platform.dirty = ["d1"]
        let cancelled = Task { await domains.signOut() }
        await until { domains.question != nil }
        #expect(domains.question?.kind == .signOut && domains.question?.names == "Krug")
        domains.answer(false)
        #expect(await !cancelled.value)
        #expect(platform.existing == ["d1": "Krug"] && platform.records.map(\.state) == [.active])
        let agreed = Task { await domains.signOut() }
        await until { domains.question != nil }
        domains.answer(true)
        #expect(await agreed.value)
        #expect(platform.existing.isEmpty && platform.records.isEmpty && domains.records.isEmpty)
    }

    @Test func signingOutWithNothingWaitingDoesntAsk() async {
        let platform = FakePlatform()
        let domains = await signedIn(platform)
        #expect(await domains.signOut())
        #expect(domains.question == nil && platform.existing.isEmpty)
    }

    @Test func theMacKeepsChangesAndSaysWhereAlsoAfterARelaunch() async {
        let platform = FakePlatform(keepsUnsynced: true)
        let domains = await signedIn(platform)
        platform.dirty = ["d1"]
        #expect(await domains.signOut())
        let kept = FilesPreserved(name: "Krug", url: URL(filePath: "/kept/Krug"))
        #expect(domains.question == nil && domains.preserved == [kept])
        let relaunched = FilesDomains(platform: platform, defaults: defaults)
        #expect(relaunched.preserved == [kept])
        relaunched.dismissPreserved(kept)
        #expect(FilesDomains(platform: platform, defaults: defaults).preserved.isEmpty)
    }

    @Test func aRemovalThatFailsIsTriedAgain() async {
        let platform = FakePlatform()
        let domains = await signedIn(platform)
        platform.refusesRemoval = true
        #expect(await domains.signOut())
        #expect(platform.records.map(\.state) == [.removing] && platform.existing == ["d1": "Krug"])
        platform.refusesRemoval = false
        // At the next launch, signed in or not.
        _ = await FilesPlaces(platform: platform).resume()
        #expect(platform.records.isEmpty && platform.existing.isEmpty)
    }

    // MARK: Someone else

    @Test func anotherAccountsPlacesGoWhenNothingWaits() async {
        let platform = FakePlatform()
        let domains = await signedIn(platform)
        #expect(await domains.apply(FilesOwner(server: home, account: "u2", device: "Mac"), families: [krug]))
        // A place of its own, not the other's.
        #expect(platform.existing["d1"] == nil && platform.existing.values.sorted() == ["Krug"])
        #expect(platform.records.map(\.account) == ["u2"])
    }

    @Test func anotherAccountsChangesAreAskedAbout() async {
        let platform = FakePlatform()
        let domains = await signedIn(platform)
        platform.dirty = ["d1"]
        let other = FilesOwner(server: home, account: "u2", device: "Mac")
        #expect(await domains.apply(other, families: [krug]))
        #expect(platform.existing["d1"] == "Krug" && domains.question?.kind == .leftovers)
        // Never with the new account's token.
        #expect(platform.records.first { $0.id == "d1" }?.state == .suspended)
        #expect(domains.records.map(\.name) == ["Krug 2"])
        domains.answer(true)
        await until { platform.existing["d1"] == nil }
        #expect(platform.existing.values.sorted() == ["Krug 2"] && platform.records.map(\.account) == ["u2"])
    }

    @Test func aFamilyTheAccountLeftGoes() async {
        let platform = FakePlatform()
        let domains = await signedIn(platform)
        #expect(await domains.apply(owner, families: []))
        #expect(platform.existing.isEmpty && platform.records.isEmpty)
    }

    @Test func inFrontAgainWhatWaitsIsReleased() async {
        let platform = FakePlatform()
        let domains = await signedIn(platform)
        domains.becameActive()
        // Unreachable and full.
        #expect(platform.calls.suffix(2) == ["resolve -1004 -1003 d1", "signal d1"])
    }
}
