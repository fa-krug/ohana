import CoreGraphics
import SwiftUI

/// The health page's data (`GET /health`), shared by the page, a member's page and the sheets:
/// each change answers with the member's new state, which replaces theirs here at once; the
/// other screens hear of it through `didChange(.health)`.
@MainActor @Observable
final class HealthStore {
    var state: LoadState<HealthOverview> = .idle

    var overview: HealthOverview? { state.value }

    func member(_ id: String) -> HealthMember? {
        overview?.members.first { $0.id == id }
    }

    /// Changes wait while what's shown is the copy on the device.
    var canChange: Bool { !state.isSaved }

    // MARK: Loading

    /// The page's GET (the prefetch asks the same): filed without `today`, like the overview.
    static func request(_ api: FamilyAPI) -> CachedGet<HealthOverview> {
        api.cached("/health", query: query, key: "/health")
    }

    /// The day the windows are worked out for and the titles' language.
    static var query: [String: String?] {
        ["today": Day.today.description, "lang": MealPlanLanguage.current]
    }

    func load(_ family: FamilyContext) async {
        let binding = Binding(get: { self.state }, set: { self.state = $0 })
        await LoadState.run(binding, Self.request(family.api))
    }

    // MARK: Changes

    /// Saves records for a member (a check-up recorded once replaces its earlier record).
    func record(_ family: FamilyContext, member: String, _ records: [HealthRecordInput]) async throws {
        guard !records.isEmpty else { return }
        let change: HealthChange = try await family.api.send(
            .post, "/health/records", query: Self.query, body: HealthRecordsBody(memberId: member, records: records))
        apply(change.member, family)
    }

    /// Records an item as done today (a vaccination added by hand with its next dose after the
    /// same interval as before).
    func doneToday(_ family: FamilyContext, member: String, item: HealthItem) async throws {
        let input = HealthRecordInput(code: item.code, day: .today, next: item.nextDose(after: .today))
        try await record(family, member: member, [input])
    }

    /// Changes a record's day (nil: unknown), status and note (the route ignores the code).
    func update(_ family: FamilyContext, record: String, _ change: HealthRecordInput) async throws {
        let answer: HealthChange = try await family.api.send(
            .patch, "/health/records/\(record)", query: Self.query, body: change)
        apply(answer.member, family)
    }

    func delete(_ family: FamilyContext, record: String) async throws {
        let change: HealthChange = try await family.api.send(
            .delete, "/health/records/\(record)", query: Self.query)
        apply(change.member, family)
    }

    /// Every child's window that closed without a record: done, date unknown.
    func markPastDone(_ family: FamilyContext, member: String) async throws {
        let change: HealthChange = try await family.api.send(
            .post, "/health/past", query: Self.query, body: HealthMemberBody(memberId: member))
        apply(change.member, family)
    }

    /// Asks the family's AI what a booklet's pages say (nothing is saved). A vision model takes its
    /// time over several pages: the request waits longer than the server's own limit
    /// (server/lib/health/scan.ts `SCAN_TIMEOUT_MS`), so its message arrives rather than a timeout.
    func scan(_ family: FamilyContext, member: String, pages: [String]) async throws -> HealthScanAnswer {
        let client = family.api.client
        let body = try APIClient.encoder.encode(HealthScanBody(memberId: member, pages: pages))
        var req = client.request(.post, family.api.path("/health/scan"), query: Self.query, body: body)
        req.timeoutInterval = Self.scanTimeout
        let (data, _) = try await client.data(for: req)
        return try await client.decode(HealthScanAnswer.self, from: data)
    }

    /// Seconds a booklet's read may take: the server gives the AI 180.
    static let scanTimeout: TimeInterval = 210

    private func apply(_ member: HealthMember, _ family: FamilyContext) {
        if case var .loaded(overview) = state,
           let index = overview.members.firstIndex(where: { $0.id == member.id }) {
            overview.members[index] = member
            withAnimation(.snappy) { state = .loaded(overview) }
        }
        family.didChange(.health)
    }
}

/// The bodies of the health routes.
private struct HealthRecordsBody: Encodable {
    let memberId: String
    let records: [HealthRecordInput]
}

private struct HealthMemberBody: Encodable {
    let memberId: String
}

private struct HealthScanBody: Encodable {
    let memberId: String
    let pages: [String]
}

/// A booklet's pages as the server takes them: cropped to the paper when picked, upright JPEGs of
/// at most 2000 px and 4 MB, base64.
nonisolated enum HealthScanPages {
    static let maxPages = 8

    @concurrent
    static func encode(_ images: [CGImage], crop: Bool) async -> [String] {
        let pages = crop ? await ScanCrop.cropped(images) : images
        return pages.prefix(maxPages).compactMap {
            KnowledgeOCR.scanJPEG($0, orientation: .up)?.base64EncodedString()
        }
    }
}

/// Finding an appointment for a due item: the assistant (it starts an appointment search), else a
/// new search of the appointments page.
enum HealthBooking {
    @MainActor
    static func canBook(_ family: FamilyContext) -> Bool {
        family.canEdit && !family.api.client.isDemo
            && (family.isEnabled(.assistant) || family.isEnabled(.appointments))
    }

    @MainActor
    static func book(_ family: FamilyContext, member: HealthMember, item: HealthItem) {
        guard family.isEnabled(.assistant) else {
            family.open(.newAppointmentSearch)
            return
        }
        let child = (member.age() ?? 0) < 18
        let name = member.name, title = item.title
        let until = item.until.map { HealthText.date($0) }
        let prompt = switch (child, until) {
        case let (true, until?):
            String(localized: "Find a pediatrician appointment for \(name)’s \(title) before \(until).")
        case (true, nil): String(localized: "Find a pediatrician appointment for \(name)’s \(title).")
        case let (false, until?):
            String(localized: "Find a GP appointment for \(name)’s \(title) before \(until).")
        case (false, nil): String(localized: "Find a GP appointment for \(name)’s \(title).")
        }
        family.ask(prompt, send: true, newChat: true)
    }
}
