import Foundation
import Observation

/// What the transaction list is filtered by (finance-store.ts Filter).
struct FinanceFilter: Hashable {
    enum Kind: String, CaseIterable, Hashable, Identifiable {
        case all = "", income, expense, transfer
        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: String(localized: "In and out")
            case .income: String(localized: "Income")
            case .expense: String(localized: "Expenses")
            case .transfer: String(localized: "Transfers")
            }
        }
    }

    /// Where they came from (the server's `source`).
    enum Source: String, CaseIterable, Hashable, Identifiable {
        case all = "", bank, notBank = "manual,csv", csv, manual
        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: String(localized: "Any origin")
            case .bank: String(localized: "Synced with the bank")
            case .notBank: String(localized: "Not from the bank")
            case .csv: String(localized: "From CSV files")
            case .manual: String(localized: "Entered in Ohana")
            }
        }
    }

    var q = ""
    /// "" = all, "none" = uncategorized, else a category id (with its subcategories).
    var category = ""
    /// "" = all, "none" = without an account, else an account id.
    var account = ""
    var kind = Kind.all
    var source = Source.all
    /// "" = all, else a payee's key (GET /finance/payees, the insights): similar spellings together.
    var payee = ""
    /// What the filter shows for `payee` (the text of its newest transaction).
    var payeeName = ""

    var isActive: Bool { activeCount > 0 }
    /// How many of account, category, kind, source and payee narrow the list (the filter menu's badge).
    var activeCount: Int {
        [!category.isEmpty, !account.isEmpty, kind != .all, source != .all, !payee.isEmpty].filter { $0 }.count
    }
}

/// The accounts' balances (by id) at the end of the day `at`.
struct FinanceBalances: Hashable {
    var at: String
    var cents: [String: Int]
}

/// A message at the bottom of the page; with `undo`, the ops that revert what it reports.
struct FinanceToast: Identifiable, Equatable {
    let id = UUID()
    var message: String
    var undo: [JSONValue]?
    /// Undo shows a finding marked as fine again (its key).
    var restoreInsight: String?
    /// Its entry in the window's undo manager (Edit → Undo), removed when the toast undoes it.
    var undoToken: FinanceUndoToken?
}

/// The target of one change's entry in the undo manager, so the toast can remove just that one.
final class FinanceUndoToken: Equatable {
    static func == (a: FinanceUndoToken, b: FinanceUndoToken) -> Bool { a === b }
}

/// The finance page's entries in the window's undo manager (Edit → Undo / Redo, ⌘Z / ⇧⌘Z):
/// each change's inverse ops. Undoing one registers the ops that revert the undo as its redo,
/// and redoing that registers the next undo.
final class FinanceUndoRegistry {
    private(set) weak var manager: UndoManager?
    /// Applies ops (`redoing`: from Redo); returns the ops that revert them, nil on failure.
    var apply: (_ ops: [JSONValue], _ redoing: Bool) async -> [JSONValue]? = { _, _ in nil }
    /// An entry was undone or redone from the menu (its toast goes away).
    var used: (FinanceUndoToken) -> Void = { _ in }
    /// The undo or redo the menu started last (tests wait for it).
    private(set) var running: Task<[JSONValue]?, Never>?
    private var tokens: [FinanceUndoToken] = []

    /// Uses the window's undo manager; the entries of another one are taken out of it.
    func attach(_ manager: UndoManager?) {
        guard manager !== self.manager else { return }
        forgetAll()
        self.manager = manager
    }

    /// Registers the ops that undo a change; nil without an undo manager.
    func register(_ ops: [JSONValue]) -> FinanceUndoToken? {
        register(Task { ops })
    }

    private func register(_ ops: Task<[JSONValue]?, Never>) -> FinanceUndoToken? {
        guard let manager, manager.isUndoRegistrationEnabled else { return nil }
        let token = FinanceUndoToken()
        tokens.append(token)
        manager.registerUndo(withTarget: token) { [weak self, weak manager, token] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let redoing = manager?.isRedoing ?? false
                self.tokens.removeAll { $0 === token }
                self.used(token)
                let apply = self.apply
                let next = Task { @MainActor () -> [JSONValue]? in
                    guard let ops = await ops.value else { return nil }
                    return await apply(ops, redoing)
                }
                self.running = next
                // Registered while undoing, this is the redo (and while redoing, the undo).
                _ = self.register(next)
            }
        }
        return token
    }

    /// Takes one entry out (its toast undid it).
    func forget(_ token: FinanceUndoToken) {
        manager?.removeAllActions(withTarget: token)
        tokens.removeAll { $0 === token }
    }

    /// Takes all of the page's entries out: when it closes, the Edit menu shouldn't change
    /// finances that aren't shown.
    func forgetAll() {
        for token in tokens { manager?.removeAllActions(withTarget: token) }
        tokens = []
    }
}

/// Counted phrases: `^[\(n) transaction](inflect: true)` becomes "1 transaction" or "3
/// transactions" in English; German has plural variants in the catalog
/// (Localization/finance.de.json).
enum FinanceText {
    static func inflected(_ value: String.LocalizationValue) -> String {
        String(AttributedString(localized: value).characters)
    }
}

struct FinanceProgress: Equatable {
    var done: Int
    var total: Int
}

/// The open family's finances (web/components/finance/finance-store.ts): accounts, categories
/// and settings, the transactions of the chosen period (filtered), the summary and its
/// comparisons. Changes go straight to the API; each one can be undone from its toast with the
/// inverse ops the API returns. The reads' answers are kept on the device (`ResponseCache`):
/// with nothing shown yet for a read, its copy shows until the server answers.
@Observable
final class FinanceStore {
    /// A read shows the copy kept on the device, from `date`, until the server answers:
    /// `updating` while it's asked, false once it couldn't be reached.
    struct SavedCopy: Equatable {
        var date: Date
        var updating: Bool
    }

    static let page = 200
    /// The most transactions one GET /finance/transactions answers.
    static let maxPage = 1000
    /// The most ops POST /finance/transactions takes.
    static let maxOps = 2000
    /// Transactions per categorize request (the server takes at most 200).
    static let categorizeBatch = 200

    let family: FamilyContext
    var api: FamilyAPI { family.api }
    /// Editors change what's shown, unless it may be stale (`showsStaleCopy`).
    var canEdit: Bool { family.canEdit && !showsStaleCopy }

    var overview: FinanceOverview? {
        didSet {
            if oldValue?.categories != overview?.categories { tree = FinanceCategoryTree(overview?.categories ?? []) }
            if oldValue?.accounts != overview?.accounts {
                accountsByID = Dictionary((overview?.accounts ?? []).map { ($0.id, $0) }) { a, _ in a }
            }
            overviewRevision &+= 1
        }
    }
    private(set) var tree = FinanceCategoryTree([])
    /// The accounts by id: the list's rows look theirs up.
    private(set) var accountsByID: [String: FinanceAccount] = [:]
    var list: FinanceTransactionList? {
        didSet {
            linkInfo = FinanceLinkInfo(list?.transactions ?? [])
            listRevision &+= 1
        }
    }
    /// The list's transfers and splits, worked out once per answer (not in every row).
    private(set) var linkInfo = FinanceLinkInfo([])
    /// Count the changes of `overview` and `list`: what the table derives from them is kept until
    /// they change (`FinanceTableRowsCache`).
    private(set) var overviewRevision = 0
    private(set) var listRevision = 0
    var summary: FinanceSummary?
    /// The columns the overview compares, for the period of `summary`.
    var comparisons: [FinanceComparison]?
    /// What the overview points out for the period (nil until loaded, and from an older server).
    var insights: FinanceInsights?
    var balances: FinanceBalances?
    /// Whether the assistant is set up: auto-categorize uses the AI too.
    var aiConfigured = false
    /// The list shown is another query's than the one asked for (it dims); a refresh of the one
    /// shown is quiet.
    var loadingList = false
    /// The next page of the list is on its way (Show more).
    private(set) var loadingMore = false
    var error: String?
    var period = FinancePeriod.current()
    var filter = FinanceFilter()
    var limit = FinanceStore.page
    /// Transactions ticked in the list.
    var selected: Set<String> = [] {
        didSet { if hasSelection == selected.isEmpty { hasSelection.toggle() } }
    }
    /// Whether any is ticked: what only needs that isn't drawn again with every tick.
    private(set) var hasSelection = false
    var categorizing: FinanceProgress?
    var toast: FinanceToast?
    /// Changes register their undo in the window's undo manager too (Edit → Undo, ⌘Z); the
    /// page attaches it.
    @ObservationIgnored let undoRegistry = FinanceUndoRegistry()

    /// What shows the copy on the device instead of the server's answer; nil once it answered.
    /// Not observed: every refresh writes them; the views read what follows from them
    /// (`showsStaleCopy`, `couldNotUpdate`), which seldom changes.
    @ObservationIgnored private(set) var overviewCopy: SavedCopy? { didSet { copiesChanged() } }
    @ObservationIgnored private(set) var listCopy: SavedCopy? { didSet { copiesChanged() } }
    @ObservationIgnored private(set) var balancesCopy: SavedCopy? { didSet { copiesChanged() } }
    @ObservationIgnored private(set) var summaryCopy: SavedCopy? { didSet { copiesChanged() } }
    /// What the list, the balances and the summary shown are for: another query shows its copy
    /// on the device (if there is one) until the server answers.
    private var listQuery: [String: String?]?
    private var balancesAt: String?
    private var summaryPeriod: FinancePeriod?

    private var knownRevision = -1
    /// The page is open (not only the settings): what it shows reloads after changes.
    private var opened = false
    private var summaryWanted = false
    private var listSeq = 0
    @ObservationIgnored private var listUnderway = false
    private var summarySeq = 0
    /// The summary's load under way: who asks for the same meanwhile waits for it (the page and
    /// the overview both ask when the page opens on it).
    private var summaryLoad: SummaryLoad?

    private struct SummaryLoad {
        let id = UUID()
        let period: FinancePeriod
        let revision: Int
        let task: Task<Void, Never>
    }

    /// The month before the one shown, loaded ahead, and those already loaded.
    private var aheadTask: Task<Void, Never>?
    private var loadedAhead: Set<FinancePeriod> = []
    private var insightsSeq = 0
    /// The period `insights` are for.
    private var insightsPeriod: FinancePeriod?
    /// The insights shown are still those of the period before: dimmed and not to be tapped until
    /// this period's are there. Taken away meanwhile, their cards went and came back a moment later.
    var insightsOutdated: Bool { insights != nil && insightsPeriod != period }
    private var balancesSeq = 0
    private var categorizeQueue: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?

    init(family: FamilyContext) {
        self.family = family
        undoRegistry.apply = { [weak self] ops, _ in
            await self?.apply(ops)
        }
        undoRegistry.used = { [weak self] token in
            if self?.toast?.undoToken === token { self?.toast = nil }
        }
    }

    /// The page's copies on the device together: the oldest one's date, updating until one of
    /// them couldn't be.
    var savedCopy: SavedCopy? {
        let copies = [overviewCopy, listCopy, balancesCopy, summaryCopy].compactMap { $0 }
        guard let date = copies.map(\.date).min() else { return nil }
        return SavedCopy(date: date, updating: copies.allSatisfy(\.updating))
    }

    /// Changes wait while what's shown may be stale: until the server first answered (the
    /// overview is still the copy) and while it can't be reached. A new period's copy, shown for
    /// the moment its answer takes, leaves the buttons alone.
    private(set) var showsStaleCopy = false
    /// A copy is shown and the server couldn't be reached for a newer answer.
    private(set) var couldNotUpdate = false

    private func copiesChanged() {
        let failed = savedCopy?.updating == false, stale = overviewCopy != nil || failed
        if couldNotUpdate != failed { couldNotUpdate = failed }
        if showsStaleCopy != stale { showsStaleCopy = stale }
    }

    /// Shows an answer unless it's what is shown already: a refresh that brings nothing new
    /// draws nothing again.
    private func show<Value: Equatable>(_ value: Value, _ path: ReferenceWritableKeyPath<FinanceStore, Value>) {
        if self[keyPath: path] != value { self[keyPath: path] = value }
    }

    var currency: String { overview?.currency ?? "EUR" }
    var categories: [FinanceCategory] { overview?.categories ?? [] }
    var accounts: [FinanceAccount] { overview?.accounts ?? [] }

    func category(_ id: String?) -> FinanceCategory? { tree.category(id) }
    func account(_ id: String?) -> FinanceAccount? { id.flatMap { accountsByID[$0] } }

    /// The account's balance on the period's balance day, else now.
    func balance(of account: FinanceAccount) -> Int {
        balances?.cents[account.id] ?? account.balanceCents
    }

    func money(_ cents: Int, sign: Bool = false, whole: Bool = false) -> String {
        FinanceMoney.format(cents, currency: currency, sign: sign, whole: whole)
    }

    // MARK: Loading

    /// Loads what the page shows when the family's finances changed elsewhere (the assistant,
    /// another screen), or the first time; not after this store's own changes.
    func revisionChanged(_ revision: Int) async {
        guard revision != knownRevision else { return }
        knownRevision = revision
        // Its own task: the page going away meanwhile (the launch goes through the tabs) cancels
        // the page's, and with the revision known nothing asked again: the copy stayed, without
        // editing.
        await Task { await reloadAll() }.value
    }

    func reloadAll() async {
        opened = true
        async let overview: Void = loadOverview()
        async let list: Void = loadList()
        async let balances: Void = loadBalances()
        async let extras: Void = loadExtras()
        async let summary: Void = summaryWanted ? loadSummary() : ()
        _ = await (overview, list, balances, extras, summary)
    }

    /// Loads only the overview (categories, accounts, settings): the settings page.
    func openSettings(_ revision: Int) async {
        guard revision != knownRevision else { return }
        knownRevision = revision
        await Task { await loadOverview() }.value
    }

    func loadOverview() async {
        let get = Self.overviewRequest(api)
        // The copy is read and decoded off the main thread; an answer that came meanwhile wins.
        if overview == nil, let copy = await get.savedOffMain(), overview == nil {
            overview = copy.value
            overviewCopy = SavedCopy(date: copy.date, updating: true)
        } else {
            overviewCopy?.updating = true
        }
        do {
            show(try await get.fetch(), \.overview)
            overviewCopy = nil
            show(nil, \.error)
        } catch {
            if overviewCopy != nil {
                // The copy stays while the failure may pass (offline, the server down): silently,
                // unless the server answered with an error.
                if APIError.isTemporary(error) {
                    overviewCopy?.updating = false
                    ErrorBanner.shared.showUnlessUnreachable(error)
                    return
                }
                overview = nil
                overviewCopy = nil
            }
            if error is CancellationError { return }
            if overview == nil { self.error = error.localizedDescription } else { ErrorBanner.shared.show(error) }
        }
    }

    /// The assistant's status: nice to have, so failures stay quiet. Not asked when the server has
    /// the assistant off.
    private func loadExtras() async {
        if family.isEnabled(.assistant),
           let status = try? await api.get("/ai/settings", as: FinanceAIStatus.self) { aiConfigured = status.configured }
    }

    func loadList() async {
        listSeq += 1
        let seq = listSeq
        listUnderway = true
        let query = Self.listQuery(period, filter, limit: limit)
        // Only the first page is kept on the device, and not a search's.
        let get = limit == Self.page && filter.q.trimmingCharacters(in: .whitespaces).isEmpty
            ? Self.listRequest(api, query) : nil
        // The copy is read and decoded off the main thread; a newer request takes over meanwhile.
        let copy = query != listQuery ? await get?.savedOffMain() : nil
        guard seq == listSeq else { return }
        if query != listQuery, let copy {
            list = copy.value
            listQuery = query
            listCopy = SavedCopy(date: copy.date, updating: true)
        } else {
            listCopy?.updating = true
        }
        show(query != listQuery, \.loadingList)
        do {
            let list = if let get { try await get.fetch() }
                else { try await fetchList(period, filter, count: limit) }
            guard seq == listSeq else { return } // a newer request is on its way
            show(list, \.list)
            listQuery = query
            listCopy = nil
            show(nil, \.error)
            // Keep only what is still shown ticked.
            let ids = Set(list.transactions.map(\.id))
            show(selected.intersection(ids), \.selected)
        } catch {
            guard seq == listSeq else { return }
            if listCopy != nil, APIError.isTemporary(error) {
                listCopy?.updating = false
                ErrorBanner.shared.showUnlessUnreachable(error)
            } else if !(error is CancellationError) {
                if listCopy != nil {
                    // Refused: as if nothing had been kept.
                    list = nil
                    listQuery = nil
                    listCopy = nil
                }
                if list == nil { self.error = error.localizedDescription } else { ErrorBanner.shared.show(error) }
            }
        }
        if seq == listSeq {
            listUnderway = false
            show(false, \.loadingList)
        }
    }

    /// The first `count` transactions, in as many requests as the server's page size needs.
    private func fetchList(_ period: FinancePeriod, _ filter: FinanceFilter,
                           count: Int) async throws -> FinanceTransactionList {
        var list = try await fetchPage(period, filter, offset: 0, limit: min(count, Self.maxPage))
        while list.transactions.count < min(count, list.total) {
            let next = try await fetchPage(period, filter, offset: list.transactions.count,
                                           limit: min(count - list.transactions.count, Self.maxPage))
            guard let longer = list.appending(next) else { break } // changed meanwhile: what came so far
            list = longer
        }
        return list
    }

    private func fetchPage(_ period: FinancePeriod, _ filter: FinanceFilter,
                           offset: Int, limit: Int) async throws -> FinanceTransactionList {
        var query = Self.listQuery(period, filter, limit: limit)
        if offset > 0 { query["offset"] = String(offset) }
        return try await api.get("/finance/transactions", query: query, as: FinanceTransactionList.self)
    }

    func loadBalances() async {
        balancesSeq += 1
        let seq = balancesSeq
        guard let at = period.balanceDay() else {
            balances = nil
            balancesAt = nil
            balancesCopy = nil
            return
        }
        // While the period runs they're today's: kept as such, so tomorrow starts with them too.
        let get = Self.balancesRequest(api, at: at)
        let copy = at != balancesAt ? await get.savedOffMain() : nil
        guard seq == balancesSeq else { return }
        if at != balancesAt, let copy {
            balances = Self.balances(copy.value, at: at)
            balancesAt = at
            balancesCopy = SavedCopy(date: copy.date, updating: true)
        } else {
            balancesCopy?.updating = true
        }
        do {
            let res = try await get.fetch()
            guard seq == balancesSeq else { return }
            show(Self.balances(res, at: at), \.balances)
            balancesAt = at
            balancesCopy = nil
        } catch {
            // Nice to have: failures stay quiet, a copy stays while they may pass.
            guard seq == balancesSeq, balancesCopy != nil else { return }
            if APIError.isTemporary(error) {
                balancesCopy?.updating = false
            } else {
                balances = nil
                balancesAt = nil
                balancesCopy = nil
            }
        }
    }

    private static func balances(_ res: FinanceAccountsAt, at: String) -> FinanceBalances {
        FinanceBalances(at: res.at ?? at, cents: Dictionary(res.accounts.map { ($0.id, $0.balanceCents) }) { a, _ in a })
    }

    /// The summary of the period, the comparison columns and the insights.
    func loadSummary() async {
        summaryWanted = true
        // Every change of the finances raises the revision, so a load from before one isn't joined.
        let period = self.period, revision = family.revision(.finance)
        if let load = summaryLoad, load.period == period, load.revision == revision {
            await load.task.value
            return
        }
        // A task of its own: the view that asked first may go while another still waits for it.
        let task = Task {
            async let insights: Void = loadInsights()
            async let summary: Void = loadSummaryAndComparisons()
            _ = await (insights, summary)
        }
        let load = SummaryLoad(period: period, revision: revision, task: task)
        summaryLoad = load
        await task.value
        if summaryLoad?.id == load.id { summaryLoad = nil }
    }

    private func loadSummaryAndComparisons() async {
        summarySeq += 1
        let seq = summarySeq
        let period = self.period
        let copy = period != summaryPeriod ? await savedSummary(period) : nil
        guard seq == summarySeq else { return }
        if period != summaryPeriod, let copy {
            summary = copy.summary
            comparisons = copy.comparisons
            summaryPeriod = period
            summaryCopy = SavedCopy(date: copy.date, updating: true)
        } else {
            if period != summaryPeriod { show(nil, \.comparisons) } // they belong to the period before
            summaryCopy?.updating = true
        }
        do {
            async let summary = fetchSummary(period.query)
            async let others = fetchComparisonSummaries(period)
            // The numbers show as soon as they're there; the comparisons follow.
            let own = try await summary
            guard seq == summarySeq else { return }
            show(own, \.summary)
            summaryPeriod = period
            let compared = try await others
            guard seq == summarySeq else { return }
            let columns: [FinanceComparison] = period.comparisonRanges().enumerated().map { index, range in
                if period.covers(range) { return .from(own, range: range) }
                return compared[index].map { .from($0, range: range) } ?? .none(range)
            }
            show(columns, \.comparisons)
            summaryCopy = nil
        } catch {
            guard seq == summarySeq else { return }
            if summaryCopy != nil, APIError.isTemporary(error) {
                summaryCopy?.updating = false
                ErrorBanner.shared.showUnlessUnreachable(error)
            } else if !(error is CancellationError) {
                if summaryCopy != nil {
                    summary = nil
                    comparisons = nil
                    summaryPeriod = nil
                    summaryCopy = nil
                }
                ErrorBanner.shared.show(error)
            }
        }
    }

    /// The period's insights: the copy on the device first, then the server's. Nice to have, so
    /// failures stay quiet (an older server has none).
    func loadInsights() async {
        insightsSeq += 1
        let seq = insightsSeq
        let period = self.period
        let get = Self.insightsRequest(api, period)
        if period != insightsPeriod {
            let copy = await get.savedOffMain()
            guard seq == insightsSeq else { return }
            if let copy {
                insights = copy.value
                insightsPeriod = period
            }
        }
        do {
            let fresh = try await get.fetch()
            guard seq == insightsSeq else { return }
            show(fresh, \.insights)
            show(period, \.insightsPeriod)
        } catch {
            guard seq == insightsSeq, insightsPeriod != period else { return }
            insights = nil
        }
    }

    /// The payees of one category (nil: uncategorized) in the period, largest first.
    func payees(category: String?, income: Bool) async throws -> FinancePayeeList {
        var query = period.query
        query["category"] = category ?? "none"
        query["kind"] = income ? "income" : "expense"
        query["limit"] = "50"
        return try await api.get("/finance/payees", query: query, as: FinancePayeeList.self)
    }

    private struct DismissBody: Encodable { let key: String }

    /// "Looks fine": hides a finding (an issue or a regular payment) for good; the toast's Undo
    /// shows it again.
    func dismissInsight(_ key: String) async {
        insights?.issues.removeAll { $0.key == key }
        insights?.recurring.removeAll { $0.key == key }
        do {
            let _: Empty = try await api.send(.post, "/finance/insights/dismiss", body: DismissBody(key: key))
            var toast = FinanceToast(message: String(localized: "Marked as fine"))
            toast.restoreInsight = key
            show(toast)
        } catch {
            ErrorBanner.shared.show(error)
        }
        await loadInsights()
    }

    /// Shows a finding marked as fine again.
    func restoreInsight(_ key: String) async {
        var request = api.client.request(.delete, api.path("/finance/insights/dismiss"))
        request.url = WeekAheadActions.restoreURL(request.url!, key: key)
        do {
            _ = try await api.client.data(for: request)
        } catch {
            ErrorBanner.shared.show(error)
        }
        await loadInsights()
    }

    private func summaryGet(_ query: [String: String?]) -> CachedGet<FinanceSummary> {
        Self.summaryRequest(api, query)
    }

    private func fetchSummary(_ query: [String: String?]) async throws -> FinanceSummary {
        try await summaryGet(query).fetch()
    }

    /// The period's summary kept on the device, with its comparisons when all of them are; from
    /// the oldest copy's date. The copies are read and decoded together, off the main thread.
    private func savedSummary(_ period: FinancePeriod) async -> (summary: FinanceSummary, comparisons: [FinanceComparison]?, date: Date)? {
        let ranges = period.comparisonRanges()
        // The summary's key first, then one per comparison (nil: no completed month yet).
        let keys: [String?] = [summaryGet(period.query).key] + ranges.map { range in
            if let from = range.from, range.to < from { return nil }
            return summaryGet(Self.summaryQuery(range)).key
        }
        let cache = api.client.cache
        let copies = await withTaskGroup(of: (Int, Saved<FinanceSummary>?).self) { group in
            for (i, key) in keys.enumerated() {
                guard let key else { continue }
                group.addTask { (i, await OffMainJSON.saved(FinanceSummary.self, cache: cache, key: key)) }
            }
            var out = [Saved<FinanceSummary>?](repeating: nil, count: keys.count)
            for await (i, copy) in group { out[i] = copy }
            return out
        }
        guard let summary = copies[0] else { return nil }
        var comparisons: [FinanceComparison] = []
        var date = summary.date
        for (range, copy) in zip(ranges, copies.dropFirst()) {
            if let from = range.from, range.to < from {
                comparisons.append(.none(range))
                continue
            }
            guard let copy else { return (summary.value, nil, summary.date) }
            comparisons.append(.from(copy.value, range: range))
            date = min(date, copy.date)
        }
        return (summary.value, comparisons, date)
    }

    /// The comparison columns' summaries by the ranges' index, asked for together; without those
    /// of the period itself (its own summary) and those without a completed month yet.
    private func fetchComparisonSummaries(_ period: FinancePeriod) async throws -> [Int: FinanceSummary] {
        try await withThrowingTaskGroup(of: (Int, FinanceSummary).self) { group in
            for (index, range) in period.comparisonRanges().enumerated() where !period.covers(range) {
                if let from = range.from, range.to < from { continue }
                let query = Self.summaryQuery(range)
                group.addTask { (index, try await self.fetchSummary(query)) }
            }
            var out: [Int: FinanceSummary] = [:]
            for try await (index, summary) in group { out[index] = summary }
            return out
        }
    }

    // MARK: Requests

    // The reads the page starts with, shared with the prefetch so both file the same copies.

    static func overviewRequest(_ api: FamilyAPI) -> CachedGet<FinanceOverview> {
        api.cached("/finance")
    }

    /// The transaction list's query for a period, filter and page size.
    static func listQuery(_ period: FinancePeriod, _ filter: FinanceFilter, limit: Int) -> [String: String?] {
        var query = period.query
        query["limit"] = String(limit)
        let q = filter.q.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty { query["q"] = q }
        if !filter.category.isEmpty { query["category"] = filter.category }
        if !filter.account.isEmpty { query["account"] = filter.account }
        if filter.kind != .all { query["kind"] = filter.kind.rawValue }
        if filter.source != .all { query["source"] = filter.source.rawValue }
        if !filter.payee.isEmpty { query["payee"] = filter.payee }
        return query
    }

    static func listRequest(_ api: FamilyAPI, _ query: [String: String?]) -> CachedGet<FinanceTransactionList> {
        api.cached("/finance/transactions", query: query)
    }

    /// The balances at the end of `at`; while the period runs they're today's: kept as such, so
    /// tomorrow starts with them too.
    static func balancesRequest(_ api: FamilyAPI, at: String) -> CachedGet<FinanceAccountsAt> {
        api.cached("/finance/accounts", query: ["at": at],
                   key: at == Day.today.description ? "/finance/accounts?at=today" : nil)
    }

    static func summaryRequest(_ api: FamilyAPI, _ query: [String: String?]) -> CachedGet<FinanceSummary> {
        api.cached("/finance/summary", query: query)
    }

    /// The insights of a period, from the device's day; kept per period (not per day).
    static func insightsRequest(_ api: FamilyAPI, _ period: FinancePeriod) -> CachedGet<FinanceInsights> {
        var query = period.query
        query["today"] = Day.today.description
        let (from, to) = period.range
        return api.cached("/finance/insights", query: query, key: "/finance/insights?from=\(from ?? "")&to=\(to ?? "")")
    }

    static func summaryQuery(_ range: FinanceComparisonRange) -> [String: String?] {
        ["from": range.from, "to": range.to]
    }

    /// The summaries the overview shows for `period`: its own and its comparisons' (those with
    /// a completed month).
    static func summaryQueries(_ period: FinancePeriod) -> [[String: String?]] {
        [period.query] + period.comparisonRanges().compactMap { range in
            if period.covers(range) { return nil }
            if let from = range.from, range.to < from { return nil }
            return summaryQuery(range)
        }
    }

    /// What is shown, after the period or the data changed.
    private func reload() async {
        guard opened else { return }
        async let list: Void = loadList()
        async let balances: Void = loadBalances()
        async let summary: Void = summaryWanted ? loadSummary() : ()
        _ = await (list, balances, summary)
    }

    /// After transactions or settings changed here: everything shown, and the other screens.
    private func changed() async {
        family.didChange(.finance)
        knownRevision = family.revision(.finance)
        async let overview: Void = loadOverview()
        async let rest: Void = reload()
        _ = await (overview, rest)
    }

    // MARK: Period, filter, selection

    func setPeriod(_ period: FinancePeriod) async {
        guard period != self.period else { return }
        self.period = period
        if !summaryWanted {
            comparisons = nil // they belong to the period before
            insights = nil
            insightsPeriod = nil
        } // else their load replaces them: gone and back a moment later, the cards jumped
        limit = Self.page
        selected = []
        aheadTask?.cancel()
        await reload()
        if period == self.period { loadAhead() }
    }

    /// Loads the month before the one shown in the background, so going back shows its copy at
    /// once; like the prefetch at launch (`Prefetch`), not in the demo nor in Low Data Mode.
    private func loadAhead() {
        let client = api.client
        guard period.mode == .month, !client.isDemo, client.cache != nil,
              Connectivity.shared.isOnline, !Connectivity.shared.isConstrained else { return }
        let before = period.stepped(-1)
        guard !loadedAhead.contains(before) else { return }
        aheadTask = Task(priority: .utility) { [weak self, api] in
            let answered = await Prefetch.run(Prefetch.finance(api, periods: [before]))
            if answered > 0, !Task.isCancelled { self?.loadedAhead.insert(before) }
        }
    }

    func step(_ step: Int) async { await setPeriod(period.stepped(step)) }

    /// The month or year with today in it (all time becomes this month).
    func goToToday() async {
        let now = FinancePeriod.current()
        await setPeriod(FinancePeriod(mode: period.mode == .all ? .month : period.mode, year: now.year, month: now.month))
    }

    func clearFilters() async {
        await setFilter { $0.category = ""; $0.account = ""; $0.kind = .all; $0.source = .all; $0.payee = ""; $0.payeeName = "" }
    }

    func setFilter(_ change: (inout FinanceFilter) -> Void) async {
        var next = filter
        change(&next)
        guard next != filter else { return }
        filter = next
        limit = Self.page
        selected = []
        await loadList()
    }

    /// The transactions behind a number of the overview: `filter` (its search kept), in `period`
    /// when given.
    func showTransactions(_ filter: FinanceFilter, period: FinancePeriod? = nil) async {
        if let period { await setPeriod(period) }
        await setFilter { $0 = filter }
    }

    /// The period's transactions of one category (with its subcategories) or all of them,
    /// without the other filters (`AppRoute.financeTransactions`).
    func showTransactions(category: String?) async {
        await setFilter { $0 = FinanceFilter(category: category ?? "") }
    }

    /// The month of `day` with all its transactions (`AppRoute.financeTransaction`); returns the
    /// transaction `id` of that day, nil when it's gone.
    func showTransaction(_ id: String, on day: Day) async -> FinanceTransaction? {
        await setPeriod(FinancePeriod(mode: .month, year: day.year, month: day.month))
        await setFilter { $0 = FinanceFilter() }
        // Asked for on its own: the month's list may not hold it (a page, still loading).
        let query = ["from": day.description, "to": day.description, "limit": "500"]
        let list = try? await api.get("/finance/transactions", query: query, as: FinanceTransactionList.self)
        return list?.transactions.first { $0.id == id }
    }

    /// The next page, added to the list. When the list is a copy, or changed since it was loaded,
    /// it's loaded anew with one page more.
    func showMore() async {
        guard !loadingMore, !loadingList else { return }
        guard let list, listCopy == nil, !listUnderway else {
            limit += Self.page
            return await loadList()
        }
        let seq = listSeq
        loadingMore = true
        defer { loadingMore = false }
        do {
            let next = try await fetchPage(period, filter, offset: list.transactions.count, limit: Self.page)
            guard seq == listSeq else { return } // another list is on its way
            limit += Self.page
            guard let longer = list.appending(next) else { return await loadList() }
            self.list = longer
            listQuery = Self.listQuery(period, filter, limit: limit)
        } catch {
            if seq == listSeq, !(error is CancellationError) { ErrorBanner.shared.show(error) }
        }
    }

    /// The list by day (the iPhone's), worked out once per answer.
    var dayGroups: [FinanceDayGroup] {
        let revision = listRevision // read: observed
        if let kept = keptGroups, kept.revision == revision { return kept.groups }
        let groups = FinanceDayGroup.groups(list?.transactions ?? [])
        keptGroups = (revision, groups)
        return groups
    }
    @ObservationIgnored private var keptGroups: (revision: Int, groups: [FinanceDayGroup])?

    var selectedTransactions: [FinanceTransaction] {
        list?.transactions.filter { selected.contains($0.id) } ?? []
    }

    // MARK: Toasts and undo

    func show(_ message: String, undo: [JSONValue]? = nil) {
        var toast = FinanceToast(message: message, undo: undo)
        if let undo, !undo.isEmpty { toast.undoToken = undoRegistry.register(undo) }
        show(toast)
    }

    private func show(_ toast: FinanceToast) {
        let undo = toast.undo ?? (toast.restoreInsight != nil ? [] : nil)
        self.toast = toast
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(undo == nil ? 4 : 8))
            if !Task.isCancelled, self?.toast?.id == toast.id { self?.toast = nil }
        }
    }

    func dismissToast() { toast = nil }

    /// Runs the toast's undo ops; its entry leaves the undo manager.
    func undoToast() async {
        if let key = toast?.restoreInsight {
            toast = nil
            await restoreInsight(key)
            return
        }
        guard let toast, let inverse = toast.undo else { return }
        self.toast = nil
        if let token = toast.undoToken { undoRegistry.forget(token) }
        await apply(inverse)
    }

    /// Applies undo (or redo) ops in chunks the API takes; returns the ops that revert them
    /// (the last chunk's first), nil on failure.
    @discardableResult
    private func apply(_ ops: [JSONValue]) async -> [JSONValue]? {
        do {
            var inverse: [JSONValue] = []
            var start = 0
            while start < ops.count {
                let chunk = Array(ops[start..<min(start + Self.maxOps, ops.count)])
                let res: FinanceChangeResult = try await api.send(.post, "/finance/transactions",
                                                                  body: JSONValue.object(["ops": .array(chunk)]))
                inverse = res.inverse + inverse
                start += Self.maxOps
            }
            await changed()
            return inverse
        } catch {
            ErrorBanner.shared.show(error)
            return nil
        }
    }

    // MARK: Transactions

    /// Applies transaction ops; the toast offers to undo them (no toast when there's nothing to
    /// undo). Returns the new ids, nil on error.
    @discardableResult
    func change(_ ops: [JSONValue], message: String) async -> [String]? {
        do {
            let res: FinanceChangeResult = try await api.send(.post, "/finance/transactions",
                                                              body: JSONValue.object(["ops": .array(ops)]))
            await changed()
            if !res.inverse.isEmpty { show(message, undo: res.inverse) }
            return res.added
        } catch {
            ErrorBanner.shared.show(error)
            return nil
        }
    }

    func setCategory(_ ids: [String], to categoryId: String?) async {
        guard !ids.isEmpty else { return }
        await change(ids.map { FinanceOp.setCategory($0, categoryId) }, message: String(localized: "Saved"))
        selected = []
    }

    func delete(_ ids: [String]) async {
        guard !ids.isEmpty else { return }
        let message = ids.count == 1 ? String(localized: "Transaction deleted")
            : FinanceText.inflected("^[\(ids.count) transaction](inflect: true) deleted")
        if await change([FinanceOp.delete(ids)], message: message) != nil { selected = [] }
    }

    /// Combines transactions into one transfer: they count once, as their sum.
    func link(_ ids: [String]) async {
        if await change([FinanceOp.link(ids)], message: String(localized: "Combined into a transfer")) != nil {
            selected = []
        }
    }

    /// Combines each pair into a transfer of its own, in one undoable step.
    @discardableResult
    func linkPairs(_ pairs: [FinanceTransferPair]) async -> Bool {
        await change(pairs.map { FinanceOp.link([$0.out.id, $0.incoming.id]) },
                     message: FinanceText.inflected("^[\(pairs.count) transfer](inflect: true) combined")) != nil
    }

    func unlink(_ id: String) async {
        await change([FinanceOp.unlink(id)], message: String(localized: "Transfer split up"))
    }

    /// Makes transactions parts of a booking: they count on their own, the booking only with
    /// what they leave over.
    func split(booking: String, parts: [String]) async {
        if await change([FinanceOp.split(booking: booking, parts: parts)],
                        message: String(localized: "Combined into a split booking")) != nil {
            selected = []
        }
    }

    /// Takes a part out of its booking, or (on a booking) all of its parts.
    func unsplit(_ transaction: FinanceTransaction) async {
        await change([FinanceOp.unsplit(transaction.id)],
                     message: transaction.splitOf != nil ? String(localized: "Taken out of the split")
                         : String(localized: "Split booking undone"))
    }

    /// The selection as a split: the largest one is the booking (the first of equal ones).
    static func splitBooking(of selected: [FinanceTransaction]) -> FinanceTransaction? {
        selected.reduce(nil) { best, t in
            guard let best else { return t }
            return abs(t.amountCents) > abs(best.amountCents) ? t : best
        }
    }

    /// Parts and split bookings can't be transfer legs; a split takes only plain transactions.
    static func canLink(_ selected: [FinanceTransaction]) -> Bool {
        selected.count >= 2 && selected.allSatisfy { $0.splitOf == nil && $0.split == nil }
    }

    static func canSplit(_ selected: [FinanceTransaction]) -> Bool {
        canLink(selected) && selected.allSatisfy { $0.transferId == nil }
    }

    /// Combines the period's split bookings with their parts, then every likely transfer.
    func autoCombine() async {
        let (from, to) = period.range
        do {
            let res: FinanceChangeResult = try await api.send(
                .post, "/finance/transfers/auto",
                body: JSONValue.object(["from": FinanceJSON.string(from), "to": FinanceJSON.string(to)]))
            let linked = res.linked ?? 0, splits = res.splits ?? 0
            if linked == 0 && splits == 0 {
                show(String(localized: "No transfers or split bookings found"))
                return
            }
            await changed()
            show(Self.combinedText(transfers: linked, splits: splits), undo: res.inverse)
        } catch {
            ErrorBanner.shared.show(error)
        }
    }

    /// "2 transfers, 1 split booking combined".
    static func combinedText(transfers: Int, splits: Int) -> String {
        var parts: [String] = []
        if transfers > 0 { parts.append(FinanceText.inflected("^[\(transfers) transfer](inflect: true)")) }
        if splits > 0 { parts.append(FinanceText.inflected("^[\(splits) split booking](inflect: true)")) }
        return String(localized: "\(parts.joined(separator: ", ")) combined")
    }

    /// Transactions of the period that look like transfers between two accounts.
    func suggestions() async throws -> [FinanceTransferPair] {
        try await api.get("/finance/transfers/suggestions", query: period.query, as: FinanceTransferSuggestions.self).pairs
    }

    // MARK: Import

    private func importBody(_ rows: [FinanceParsedRow], accountId: String?, auto: Bool, dryRun: Bool) -> JSONValue {
        var body: [String: JSONValue] = ["rows": .array(rows.map(\.json)), "dryRun": .bool(dryRun)]
        if let accountId { body["accountId"] = .string(accountId) }
        if auto { body["autoTransfers"] = .bool(true) }
        return .object(body)
    }

    /// A dry run of an import: which rows are there already, how much would be combined.
    func checkImport(_ rows: [FinanceParsedRow], accountId: String?, auto: Bool) async throws -> FinanceImportResult {
        try await api.send(.post, "/finance/import", body: importBody(rows, accountId: accountId, auto: auto, dryRun: true))
    }

    func importRows(_ rows: [FinanceParsedRow], accountId: String?, auto: Bool) async throws -> FinanceImportResult {
        let res: FinanceImportResult = try await api.send(
            .post, "/finance/import", body: importBody(rows, accountId: accountId, auto: auto, dryRun: false))
        await changed()
        let skipped = res.duplicates.count
        if !res.ids.isEmpty {
            var message = FinanceText.inflected("Imported ^[\(res.added) transaction](inflect: true)")
            if skipped > 0 { message += " " + String(localized: "(\(skipped) already there)") }
            let transfers = res.transfers ?? 0, splits = res.splits ?? 0
            if transfers > 0 || splits > 0 { message += " · " + Self.combinedText(transfers: transfers, splits: splits) }
            show(message, undo: [FinanceOp.delete(res.ids)])
        } else {
            show(FinanceText.inflected("Nothing new: ^[\(skipped) transaction](inflect: true) already there"))
        }
        return res
    }

    /// Remembers how a bank's files map (by their header), newest first.
    func saveMapping(_ mapping: FinanceCSVMapping) async {
        guard !mapping.signature.isEmpty else { return }
        let rest = (overview?.csvMappings ?? []).filter { $0["signature"]?.stringValue != mapping.signature }
        await saveSettings(["csvMappings": .array(Array(([mapping.json] + rest).prefix(20)))])
    }

    func deleteMapping(_ signature: String) async {
        let rest = (overview?.csvMappings ?? []).filter { $0["signature"]?.stringValue != signature }
        await saveSettings(["csvMappings": .array(rest)])
    }

    // MARK: Bank connection

    /// The accounts that sync with their bank, and the ones a CSV file can go to.
    var linkedAccounts: [FinanceAccount] { accounts.filter { $0.bank != nil } }
    var csvAccounts: [FinanceAccount] { accounts.filter { $0.bank == nil } }

    /// Links the account to its bank, or changes the link (PUT …/bank); false when it failed.
    @discardableResult
    func linkBank(_ accountId: String, _ body: JSONValue) async -> Bool {
        let saved: FinanceAccount? = await withOverview {
            try await api.send(.put, "/finance/accounts/\(accountId)/bank", body: body)
        }
        return saved != nil
    }

    /// Removes the account's link; its transactions stay.
    @discardableResult
    func unlinkBank(_ accountId: String) async -> Bool {
        let saved: FinanceAccount? = await withOverview {
            try await api.send(.delete, "/finance/accounts/\(accountId)/bank")
        }
        return saved != nil
    }

    private static func syncPath(_ accountId: String) -> String { "/finance/accounts/\(accountId)/bank/sync" }

    /// Starts a sync (or answers the one under way); `full`: of the bank's whole history,
    /// taking over the account's matching transactions.
    func startSync(_ accountId: String, full: Bool = false) async throws -> FinanceBankSync {
        try await api.send(.post, Self.syncPath(accountId), body: JSONValue.object(full ? ["full": .bool(true)] : [:]))
    }

    /// The account's latest sync.
    func syncStatus(_ accountId: String) async throws -> FinanceBankSync {
        try await api.get(Self.syncPath(accountId))
    }

    /// Answers the bank's challenge with a typed TAN.
    func sendTan(_ accountId: String, _ tan: String) async throws -> FinanceBankSync {
        try await api.send(.post, Self.syncPath(accountId) + "/tan", body: JSONValue.object(["tan": .string(tan)]))
    }

    /// Stops a sync that hasn't finished; best effort (the sheet closes either way).
    func cancelSync(_ accountId: String) async {
        let _: FinanceBankSync? = try? await api.send(.delete, Self.syncPath(accountId))
    }

    /// The syncs of every linked account at once (Sync All).
    private static let syncAllPath = "/finance/bank/sync"

    private struct Syncs: Decodable { var syncs: [FinanceBankSync] }

    /// Starts a sync of every linked account; the server runs those with the same bank login one
    /// after the other, so one TAN does for them all. Nil from an older server without it.
    func startAllSyncs() async throws -> [FinanceBankSync]? {
        do {
            let answer: Syncs = try await api.send(.post, Self.syncAllPath, body: JSONValue.object([:]))
            return answer.syncs
        } catch let error as APIError where error.status == 404 || error.status == 405 {
            return nil
        }
    }

    /// The latest sync of each linked account.
    func allSyncStatus() async throws -> [FinanceBankSync] {
        let answer: Syncs = try await api.get(Self.syncAllPath)
        return answer.syncs
    }

    /// Stops every sync that hasn't finished; best effort (the sheet closes either way).
    func cancelAllSyncs() async {
        let _: Syncs? = try? await api.send(.delete, Self.syncAllPath)
    }

    /// After a finished sync, as after a CSV import: everything reloads, the toast offers to
    /// take the new transactions out again.
    func synced(_ result: FinanceBankSync.Result) async {
        await changed()
        if !result.ids.isEmpty {
            var message = FinanceText.inflected("Imported ^[\(result.added) transaction](inflect: true)")
            if result.duplicates > 0 { message += " " + String(localized: "(\(result.duplicates) already there)") }
            if result.transfers > 0 || result.splits > 0 {
                message += " · " + Self.combinedText(transfers: result.transfers, splits: result.splits)
            }
            show(message, undo: [FinanceOp.delete(result.ids)])
        }
    }

    // MARK: Auto-categorize

    private var language: String { Locale.current.language.languageCode?.identifier == "de" ? "de" : "en" }

    /// How transactions are sorted: with the family's AI, which the person agreed to, or only like
    /// similar earlier ones.
    enum Sorting: Equatable {
        case withAI(AIAgreement)
        case similarOnly
    }

    /// Asks for the consent when the person has the transactions sorted (the finance page shows it).
    let consentPrompt = AIConsentPrompt()

    /// What the person allows; `asks`: they started it themselves. Nil: not at all, as an older server
    /// would ask the AI whatever it's told.
    func sorting(asks: Bool) async throws -> Sorting? {
        let provider = try await AIProvider.current(api)
        let consent = AIConsent(api: api)
        if let agreement = consent.agreement(with: provider) { return .withAI(agreement) }
        if asks, provider.configured, let agreement = await consentPrompt.ask(provider, consent: consent) {
            return .withAI(agreement)
        }
        return provider.sortsWithoutAI || !provider.configured ? .similarOnly : nil
    }

    /// POST /ai/categorize.
    private func sort(_ body: [String: JSONValue], _ sorting: Sorting) async throws -> FinanceCategorizeResult {
        var body = body
        body["lang"] = .string(language)
        switch sorting {
        case let .withAI(agreement):
            return try await api.sendToAI(agreement, .post, "/ai/categorize", body: JSONValue.object(body))
        case .similarOnly:
            body["similarOnly"] = .bool(true)
            return try await api.send(.post, "/ai/categorize", body: JSONValue.object(body))
        }
    }

    /// Sorts the period's uncategorized transactions into categories (like similar ones, the
    /// rest with the AI, once the person agreed to it), in batches. Does nothing while a run is going on.
    func autoCategorize() async {
        guard categorizing == nil, consentPrompt.request == nil else { return }
        let (from, to) = period.range
        await categorize(asks: true) { call in
            var skip = 0, done = 0, total = 0
            while true {
                let res = try await call(["from": FinanceJSON.string(from), "to": FinanceJSON.string(to),
                                          "skip": FinanceJSON.int(skip)])
                done += res.considered
                if total == 0 { total = res.considered + res.remaining }
                self.categorizing = FinanceProgress(done: done, total: total)
                if res.considered == 0 || res.remaining == 0 { return }
                skip += res.considered - res.changed
            }
        }
    }

    /// Sorts the given transactions (just imported or synced) into categories. By itself, so nobody is
    /// asked: without the person's consent only like similar ones.
    func categorize(ids: [String]) async {
        guard !ids.isEmpty else { return }
        await categorize(asks: false) { call in
            self.categorizing = FinanceProgress(done: 0, total: ids.count)
            var start = 0
            while start < ids.count {
                let batch = Array(ids[start..<min(start + Self.categorizeBatch, ids.count)])
                _ = try await call(["ids": FinanceJSON.ids(batch)])
                start += Self.categorizeBatch
                self.categorizing = FinanceProgress(done: min(start, ids.count), total: ids.count)
            }
        }
    }

    /// Whether a new transaction left without a category can be sorted when it is saved.
    var sortsOnSave: Bool { family.isEnabled(.assistant) && !categories.isEmpty }

    /// Sorts a scanned receipt's new transaction into a category (POST /ai/categorize: like
    /// similar ones, else, with the person's consent, the AI); the toast names it. Quiet when nothing fits.
    func categorizeReceipt(_ id: String) async {
        do {
            guard let sorting = try await sorting(asks: false) else { return }
            let res = try await sort(["ids": FinanceJSON.ids([id])], sorting)
            guard res.changed > 0 else { return }
            await changed()
            let categoryId = res.assignments?.first { $0.id == id }?.categoryId
            let name = category(categoryId)?.label ?? ""
            show(String(localized: "Sorted into \(name)"), undo: res.inverse)
        } catch is CancellationError {
        } catch {
            ErrorBanner.shared.show(String(localized: "The AI couldn’t sort: \(error.localizedDescription)"))
        }
    }

    /// One request of a categorize job.
    private typealias CategorizeCall = ([String: JSONValue]) async throws -> FinanceCategorizeResult

    /// Runs one categorize job after the ones before it; reports with a toast whose undo
    /// reverts all of the job's calls.
    private func categorize(asks: Bool,
                            _ run: @escaping (_ call: @escaping CategorizeCall) async throws -> Void) async {
        let sorting: Sorting
        do {
            guard let allowed = try await self.sorting(asks: asks) else { return }
            sorting = allowed
        } catch {
            if !(error is CancellationError) {
                ErrorBanner.shared.show(String(localized: "The AI couldn’t sort: \(error.localizedDescription)"))
            }
            return
        }
        let previous = categorizeQueue
        let job = Task { [self] in
            await previous?.value
            categorizing = FinanceProgress(done: 0, total: 0)
            var inverses: [[JSONValue]] = []
            var changedCount = 0, matched = 0
            var failure: (any Error)?
            do {
                try await run { body in
                    let res = try await self.sort(body, sorting)
                    inverses.append(res.inverse)
                    changedCount += res.changed
                    matched += res.matched
                    return res
                }
            } catch {
                failure = error
            }
            categorizing = nil
            if changedCount > 0 {
                await changed()
                var text = FinanceText.inflected("Sorted ^[\(changedCount) transaction](inflect: true) into categories")
                if matched > 0 { text += " " + String(localized: "(\(matched) like similar ones)") }
                // The last call's inverse first.
                show(text, undo: inverses.reversed().flatMap { $0 })
            }
            if let failure, !(failure is CancellationError) {
                ErrorBanner.shared.show(String(localized: "The AI couldn’t sort: \(failure.localizedDescription)"))
            } else if changedCount == 0 {
                show(String(localized: "No transaction could be sorted"))
            }
        }
        categorizeQueue = job
        await job.value
    }

    // MARK: Categories, accounts, settings

    /// Runs a settings change, then reloads the overview (also after a failure).
    @discardableResult
    private func withOverview<T>(_ work: () async throws -> T) async -> T? {
        do {
            let out = try await work()
            await changed()
            return out
        } catch {
            ErrorBanner.shared.show(error)
            await loadOverview()
            return nil
        }
    }

    private func saveSettings(_ patch: [String: JSONValue]) async {
        await withOverview {
            overview = try await api.send(.patch, "/finance/settings", body: JSONValue.object(patch), as: FinanceOverview.self)
        }
    }

    func setCurrency(_ currency: String) async { await saveSettings(["currency": .string(currency)]) }

    /// Sets the statistic average the overview compares with; nil removes it.
    func setBenchmark(_ benchmark: FinanceBenchmark?) async {
        await saveSettings(["benchmark": benchmark.map { FinanceJSON.encode($0) } ?? .null])
    }

    /// A new category at the top level or (with its color) under `parent`.
    @discardableResult
    func addCategory(name: String, parent: FinanceCategory? = nil,
                     color: String? = nil, icon: String = "") async -> FinanceCategory? {
        await withOverview {
            try await api.send(.post, "/finance/categories", body: JSONValue.object([
                "name": .string(name),
                "color": .string(color ?? parent?.color ?? FinanceColor.next(used: categories.map(\.color))),
                "icon": .string(icon),
                "parentId": FinanceJSON.string(parent?.id),
            ]), as: FinanceCategory.self)
        }
    }

    /// Changes any of name, color, icon, parentId (`.null`: top level), position; false
    /// when it failed (the banner says why).
    @discardableResult
    func updateCategory(_ id: String, _ patch: [String: JSONValue]) async -> Bool {
        let saved: FinanceCategory? = await withOverview {
            try await api.send(.patch, "/finance/categories/\(id)", body: JSONValue.object(patch))
        }
        return saved != nil
    }

    /// Moves the category up or down among its siblings.
    func moveCategory(_ id: String, by step: Int) async {
        let changes = tree.reorder(id, by: step)
        guard !changes.isEmpty else { return }
        await withOverview {
            for (id, position) in changes {
                let _: FinanceCategory = try await api.send(.patch, "/finance/categories/\(id)",
                                                            body: JSONValue.object(["position": FinanceJSON.int(position)]))
            }
        }
    }

    /// Deletes the category; its subcategories and transactions move to its parent.
    func deleteCategory(_ id: String) async {
        await withOverview {
            let _: JSONValue = try await api.send(.delete, "/finance/categories/\(id)")
        }
        if filter.category == id { await setFilter { $0.category = "" } }
    }

    func addDefaultCategories() async {
        await withOverview {
            let _: [FinanceCategory] = try await api.send(.post, "/finance/categories/defaults",
                                                          body: JSONValue.object(["lang": .string(language)]))
        }
    }

    @discardableResult
    func addAccount(name: String, color: String? = nil, icon: String = "", openingCents: Int = 0) async -> FinanceAccount? {
        await withOverview {
            try await api.send(.post, "/finance/accounts", body: JSONValue.object([
                "name": .string(name),
                "color": .string(color ?? FinanceColor.next(used: accounts.map(\.color))),
                "icon": .string(icon),
                "openingCents": FinanceJSON.int(openingCents),
            ]), as: FinanceAccount.self)
        }
    }

    /// Changes any of name, color, icon, openingCents, position; false when it failed.
    @discardableResult
    func updateAccount(_ id: String, _ patch: [String: JSONValue]) async -> Bool {
        let saved: FinanceAccount? = await withOverview {
            try await api.send(.patch, "/finance/accounts/\(id)", body: JSONValue.object(patch))
        }
        return saved != nil
    }

    /// Swaps the account with its neighbor.
    func moveAccount(_ id: String, by step: Int) async {
        var list = accounts
        guard let i = list.firstIndex(where: { $0.id == id }), list.indices.contains(i + step) else { return }
        list.swapAt(i, i + step)
        let a = list[i], b = list[i + step]
        await withOverview {
            let _: FinanceAccount = try await api.send(.patch, "/finance/accounts/\(a.id)",
                                                       body: JSONValue.object(["position": FinanceJSON.int(i)]))
            let _: FinanceAccount = try await api.send(.patch, "/finance/accounts/\(b.id)",
                                                       body: JSONValue.object(["position": FinanceJSON.int(i + step)]))
        }
    }

    /// Deletes the account with its transactions; there is no undo.
    func deleteAccount(_ id: String) async {
        await withOverview {
            let _: JSONValue = try await api.send(.delete, "/finance/accounts/\(id)")
        }
        if filter.account == id { await setFilter { $0.account = "" } }
    }

    /// Deletes all transactions, accounts, categories and settings; there is no undo.
    func clearAll() async {
        await withOverview {
            overview = try await api.send(.delete, "/finance", as: FinanceOverview.self)
        }
    }
}
