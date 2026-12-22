import Foundation

/// Loads the selected family's main screens in the background, so their copies on the device
/// (`ResponseCache`) are there before they're opened,
/// offline too. The app model starts it once the server answered, when the family changes and
/// when the connection comes back; at most every `interval` per family, never in the demo nor in
/// Low Data Mode. A new family or server stops the one under way.
final class Prefetcher {
    /// How long a family's prefetch counts as fresh.
    static var interval: TimeInterval = 15 * 60
    /// The pause before it starts, so the screen on show loads first.
    static var delay = Duration.seconds(3)

    private var task: Task<Void, Never>?
    /// The server and family under way.
    private var running: String?
    /// When each server's family was last loaded (some answer came).
    private var loaded: [String: Date] = [:]

    var isRunning: Bool { running != nil }

    /// Loads `family` unless it's under way or was loaded lately; another family's prefetch stops.
    func start(_ family: FamilyContext) {
        let client = family.api.client
        guard !client.isDemo, client.cache != nil else { return }
        let key = "\(client.baseURL.absoluteString)|\(family.api.familyID)"
        guard running != key else { return }
        cancel()
        let connectivity = Connectivity.shared
        guard connectivity.isOnline, !connectivity.isConstrained else { return }
        if let last = loaded[key], Date().timeIntervalSince(last) < Self.interval { return }
        running = key
        task = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: Self.delay)
            guard !Task.isCancelled else { return }
            let answered = await Prefetch.load(family)
            guard !Task.isCancelled, let self else { return }
            if answered > 0 { loaded[key] = Date() }
            running = nil
        }
    }

    /// Stops what's under way (the server or family changed).
    func cancel() {
        task?.cancel()
        task = nil
        running = nil
    }
}

/// What the prefetch loads: each module's main GETs, the way its screen asks for them (the
/// screens' `request` builders), so the screen finds the copy. Quiet: a failure is skipped, the
/// screen asks again when it opens. Only modules the server has on.
enum Prefetch {
    /// One request, and those its answer leads to (the plan's recipes).
    struct Job: Sendable {
        let run: @MainActor () async throws -> [Job]
    }

    /// Requests at a time.
    static let width = 3
    /// The most recipes of the plan loaded ahead.
    static let maxRecipes = 30

    /// Loads `family`'s screens; the number of requests answered.
    @discardableResult
    static func load(_ family: FamilyContext) async -> Int {
        await run(jobs(family))
    }

    static func jobs(_ family: FamilyContext) -> [Job] {
        let api = family.api
        var jobs: [Job] = [
            fetch(OverviewView.request(api)),
            fetch(WeekAheadView.request(api)),
            // As `CalendarStore.load` asks for the year it opens on.
            fetch(api.cached("", query: ["year": String(CalendarStore.lastYear ?? Day.today.year)],
                             as: CalendarState.self)),
        ]
        if family.isEnabled(.meals) {
            jobs += [
                Job { try await planRecipes(api, MealPlanView.request(api).fetch()) },
                fetch(RecipeListModel.firstPage(api, RecipeListModel.opening, limit: RecipeListModel.pageSize)),
                fetch(RecipeTagsView.request(api)),
                fetch(RecipeListModel.statusRequest(api)),
                Job { _ = try await RecipeCatalogCache.load(api); return [] },
            ]
            // The plan's recipe column and swapping a meal: editors only.
            if family.canEdit { jobs.append(Job { _ = try await MealPlanRecipes.fetch(api); return [] }) }
        }
        if family.isEnabled(.finance) { jobs += finance(api) }
        if family.isEnabled(.appointments) { jobs.append(fetch(AppointmentsView.request(api))) }
        if family.isEnabled(.chores) { jobs += [fetch(ChoresStore.pageRequest(api)), fetch(ChoresStore.agendaRequest(api, around: Day.today))] }
        if family.isEnabled(.health) { jobs.append(fetch(HealthStore.request(api))) }
        if family.isEnabled(.assistant) {
            jobs += [fetch(AssistantChatStore.chatsRequest(api)), fetch(AssistantChatStore.settingsRequest(api))]
        }
        jobs.append(fetch(FamilySettingsModel.request(api)))
        return jobs
    }

    /// Runs `jobs` and those they lead to, `width` at a time, until done or cancelled; the number
    /// that succeeded.
    static func run(_ jobs: [Job]) async -> Int {
        var waiting = jobs
        var answered = 0
        await withTaskGroup(of: [Job]?.self) { group in
            var running = 0
            while true {
                while running < width, !waiting.isEmpty, !Task.isCancelled {
                    let job = waiting.removeFirst()
                    group.addTask(priority: .utility) { try? await job.run() }
                    running += 1
                }
                guard let result = await group.next() else { break }
                running -= 1
                if let more = result {
                    answered += 1
                    waiting += more
                }
            }
        }
        return answered
    }

    /// Keeps the answer without decoding it on the main actor: the screen decodes its copy.
    private static func fetch<Value>(_ get: CachedGet<Value>) -> Job {
        Job { try await get.refresh(); return [] }
    }

    /// The recipes of the plan's active iteration, so they can be cooked offline.
    private static func planRecipes(_ api: FamilyAPI, _ response: MealPlanResponse) -> [Job] {
        var seen = Set<String>()
        let ids = (response.plan?.activeIteration?.entries ?? []).map(\.recipeId).filter { seen.insert($0).inserted }
        return ids.prefix(maxRecipes).map { fetch(MealsRecipeDetailView.request(api, recipeID: $0)) }
    }

    /// What the finance page starts with (`FinanceStore.reloadAll`): this month, no filter, the
    /// first page, the balances and the summary with its comparisons and insights; and the month
    /// before, the one looked at next.
    private static func finance(_ api: FamilyAPI) -> [Job] {
        let period = FinancePeriod.current()
        return [fetch(FinanceStore.overviewRequest(api))] + finance(api, periods: [period, period.stepped(-1)])
    }

    /// What the finance page shows of the periods.
    static func finance(_ api: FamilyAPI, periods: [FinancePeriod]) -> [Job] {
        var jobs: [Job] = []
        var summaries: [[String: String?]] = [] // a month is also the next one's comparison
        for period in periods {
            let list = FinanceStore.listQuery(period, FinanceFilter(), limit: FinanceStore.page)
            jobs.append(fetch(FinanceStore.listRequest(api, list)))
            if let day = period.balanceDay() { jobs.append(fetch(FinanceStore.balancesRequest(api, at: day))) }
            for query in FinanceStore.summaryQueries(period) where !summaries.contains(query) {
                summaries.append(query)
                jobs.append(fetch(FinanceStore.summaryRequest(api, query)))
            }
            jobs.append(fetch(FinanceStore.insightsRequest(api, period)))
        }
        return jobs
    }
}
