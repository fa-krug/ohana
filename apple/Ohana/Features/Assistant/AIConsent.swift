import Foundation
import Observation

// Each person's consent, on this device, to their data going to the family's AI provider. The rule is
// in the types: whatever goes on to the AI is made by `FamilyAPI.aiRequest` / `sendToAI`, which take an
// `AIAgreement`, and only `AIConsent` hands one out, after the person agreed to that very provider
// (`AIConsentSheet`). A new feature that sends personal data there needs one too. (The family's
// documents are apart: an editor allows them for the family, `KnowledgeConsentSection`.)

/// Proof that the signed-in person agreed to their data going to the AI provider at `host`.
struct AIAgreement: Equatable {
    let host: String

    fileprivate init(host: String) { self.host = host }
}

/// The family's AI provider as the settings name it (GET /ai/settings).
nonisolated struct AIProvider: Equatable, Sendable {
    var configured: Bool
    /// "api.openai.com", "nas.local:11434"; "" when an older server doesn't tell a viewer.
    var host: String
    /// The server can sort transactions without the AI (`similarOnly`); an older one ignores that and
    /// would ask it.
    var sortsWithoutAI: Bool

    /// Asked now, not from the device's copy: the consent is for the provider the data goes to.
    @MainActor
    static func current(_ api: FamilyAPI) async throws -> AIProvider {
        try await AssistantChatStore.settingsRequest(api).fetch().provider
    }
}

extension AssistantSettings {
    var provider: AIProvider {
        // An older server: as a newer one names it, with a port of its own.
        let url = baseUrl.flatMap { URL(string: $0) }
        let named = url.flatMap { url in url.host().map { $0 + (url.port.map { ":\($0)" } ?? "") } }
        let host = providerHost ?? named ?? ""
        return AIProvider(configured: configured, host: host.lowercased(), sortsWithoutAI: documents != nil)
    }
}

/// What the signed-in person allowed on this device, for one family: kept in the defaults per server,
/// account, family and provider, until they withdraw it or the device signs out.
struct AIConsent {
    /// What of the device goes with every message, once turned on. Off at first, whatever the system
    /// allows Ohana already (the calendar sync, the shopping list).
    enum Sharing: String, CaseIterable, Codable {
        case calendars, reminders
    }

    private struct Record: Codable {
        /// The providers agreed to, by host.
        var agreed: [String: Date] = [:]
        /// The providers "Not Now" was answered for: what asks by itself doesn't ask again.
        var declined: Set<String> = []
        var shares: Set<Sharing> = []
    }

    // leuchtfeuer:ignore mobsfscan:ios_hardcoded_secret the name of a UserDefaults entry
    private static let key = "aiConsent"
    /// Tests keep theirs apart.
    static var defaults = UserDefaults.standard

    /// The demo sends nothing anywhere: never asked.
    private let isDemo: Bool
    /// Nil while it isn't known whose consent it would be: then there is none.
    private let scope: String?

    init(api: FamilyAPI) {
        isDemo = api.client.isDemo
        scope = api.client.account.map { Self.prefix(api.client.baseURL) + "\($0)|\(api.familyID)" }
    }

    private static func prefix(_ server: URL) -> String { server.absoluteString + "|" }

    /// The proof for `provider`, once the person agreed to it.
    func agreement(with provider: AIProvider) -> AIAgreement? {
        guard isDemo || record.agreed[provider.host] != nil else { return nil }
        return AIAgreement(host: provider.host)
    }

    /// There is someone to ask.
    var canAsk: Bool { scope != nil }

    /// The person agreed; nil when nobody could be asked.
    @discardableResult
    func agree(to provider: AIProvider) -> AIAgreement? {
        guard scope != nil else { return nil }
        change {
            $0.agreed[provider.host] = .now
            $0.declined.remove(provider.host)
        }
        return AIAgreement(host: provider.host)
    }

    func decline(_ provider: AIProvider) {
        change { $0.declined.insert(provider.host) }
    }

    func declined(_ provider: AIProvider) -> Bool { record.declined.contains(provider.host) }

    /// Takes the consent back, for every provider agreed to; what is shared is off again.
    func withdraw() {
        change {
            $0.declined.formUnion($0.agreed.keys)
            $0.agreed = [:]
            $0.shares = []
        }
    }

    func shares(_ sharing: Sharing) -> Bool { record.shares.contains(sharing) }

    /// What `read` gives of the device, for a message: nil, unread, unless it's shared.
    func shared<T>(_ sharing: Sharing, _ read: () async -> T?) async -> T? {
        shares(sharing) ? await read() : nil
    }

    func setShares(_ sharing: Sharing, _ isOn: Bool) {
        change { if isOn { $0.shares.insert(sharing) } else { $0.shares.remove(sharing) } }
    }

    /// Signing out: nobody's consent on `server` is kept.
    static func forget(server: URL) {
        save(all.filter { !$0.key.hasPrefix(prefix(server)) })
    }

    // MARK: Kept

    private var record: Record { scope.flatMap { Self.all[$0] } ?? Record() }

    private func change(_ change: (inout Record) -> Void) {
        guard let scope else { return }
        var all = Self.all
        change(&all[scope, default: Record()])
        Self.save(all)
    }

    private static var all: [String: Record] {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([String: Record].self, from: $0) } ?? [:]
    }

    private static func save(_ all: [String: Record]) {
        defaults.set(try? JSONEncoder().encode(all), forKey: key)
    }
}

extension FamilyAPI {
    /// A request whose body goes on to the family's AI provider: only with the person's agreement.
    func aiRequest(_ agreement: AIAgreement, _ method: HTTPMethod, _ sub: String, query: [String: String?] = [:],
                   body: Data?, contentType: String? = "application/json") -> URLRequest {
        client.request(method, path(sub), query: query, body: body, contentType: contentType)
    }

    /// Sends JSON that goes on to the family's AI provider.
    func sendToAI<T: Decodable>(_ agreement: AIAgreement, _ method: HTTPMethod, _ sub: String,
                                query: [String: String?] = [:], body: some Encodable,
                                timeout: TimeInterval? = nil, as type: T.Type = T.self) async throws -> T {
        var request = aiRequest(agreement, method, sub, query: query, body: try APIClient.encoder.encode(body))
        if let timeout { request.timeoutInterval = timeout }
        let (data, _) = try await client.data(for: request)
        return try client.decode(T.self, from: data)
    }
}

/// Asks for the consent where a view shows it (`aiConsentSheet`), and hands the answer to whoever
/// waits: one per place that can present a sheet, as another sheet may cover the page.
@Observable
final class AIConsentPrompt {
    struct Request: Identifiable {
        let id = UUID()
        let provider: AIProvider
        let consent: AIConsent
    }

    /// What the sheet asks for; nil: no sheet.
    private(set) var request: Request?
    @ObservationIgnored private var agreement: AIAgreement?
    @ObservationIgnored private var waiting: [CheckedContinuation<AIAgreement?, Never>] = []

    /// The agreement to `provider`: at once when it is there, else once the sheet has gone; nil for
    /// Not Now.
    func ask(_ provider: AIProvider, consent: AIConsent) async -> AIAgreement? {
        if let agreement = consent.agreement(with: provider) { return agreement }
        guard consent.canAsk else { return nil }
        if request == nil { request = Request(provider: provider, consent: consent) }
        return await withCheckedContinuation { waiting.append($0) }
    }

    /// Agree or Not Now (also swiping the sheet away). Who waits hears of it in `dismissed`: what comes
    /// next may be a presentation of its own.
    func answer(_ agrees: Bool) {
        guard let request else { return }
        self.request = nil
        if agrees {
            agreement = request.consent.agree(to: request.provider)
        } else {
            request.consent.decline(request.provider)
        }
    }

    /// The sheet has gone (or what would show it): without an answer nothing was agreed.
    func dismissed() {
        let agreement = agreement, waiting = waiting
        self.agreement = nil
        self.waiting = []
        request = nil
        for continuation in waiting { continuation.resume(returning: agreement) }
    }
}
